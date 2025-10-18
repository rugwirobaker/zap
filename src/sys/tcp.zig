const std = @import("std");
const bindings = @import("../bindings.zig");
const c = bindings.c;
const Runtime = @import("../runtime.zig").Runtime;
const Engine = @import("../engine.zig").Engine;
const xev = @import("xev");

/// Represents a listening TCP server created by `Zap.listen()`
pub const ServerContext = struct {
    runtime: *Runtime,
    tcp: xev.TCP,
    accept_completion: xev.Completion = .{},
    bound_address: std.net.Address,
    js_object: c.JSObjectRef, // JS Server object wrapping this context (GC-protected)

    // JavaScript handlers (all GC-protected)
    // These serve as a template, shared by all connections accepted by this server
    handler_data: c.JSObjectRef, // Required: data(connection, data)
    handler_open: ?c.JSObjectRef, // Optional: open(connection)
    handler_close: ?c.JSObjectRef, // Optional: close(connection)
    handler_drain: ?c.JSObjectRef, // Optional: drain(connection)
    handler_error: ?c.JSObjectRef, // Optional: error(connection, error)

    // Server state
    active: bool,
    referenced: bool = true,
    closing: bool = false, // Server is being closed (via close() method)
    close_callback: ?c.JSObjectRef = null, // GC-protected callback for close() completion
    accept_cancel_completion: xev.Completion = .{}, // Completion for canceling accept
    active_connections: std.ArrayList(*ConnectionContext),

    pub fn deinit(self: *ServerContext) void {
        const allocator = self.runtime.allocator;

        // Note: Accept completion is cancelled via loop.cancel() when stop/close is called
        // This allows event loop to exit immediately

        // Unprotect js_object from GC
        const ctx = self.runtime.engine.ctx;
        c.JSValueUnprotect(ctx, self.js_object);
        self.runtime.protected_count -= 1;

        // Unprotect close callback if present
        if (self.close_callback) |callback| {
            c.JSValueUnprotect(ctx, callback);
            self.runtime.protected_count -= 1;
        }

        // Unprotect all handlers from GC
        c.JSValueUnprotect(ctx, self.handler_data);
        if (self.handler_open) |h| c.JSValueUnprotect(ctx, h);
        if (self.handler_close) |h| c.JSValueUnprotect(ctx, h);
        if (self.handler_drain) |h| c.JSValueUnprotect(ctx, h);
        if (self.handler_error) |h| c.JSValueUnprotect(ctx, h);

        // Update protected count
        var handler_count: usize = 1; // handler_data is required
        if (self.handler_open != null) handler_count += 1;
        if (self.handler_close != null) handler_count += 1;
        if (self.handler_drain != null) handler_count += 1;
        if (self.handler_error != null) handler_count += 1;
        self.runtime.protected_count -= handler_count;

        // Close all active connections
        for (self.active_connections.items) |conn| {
            conn.deinit();
            allocator.destroy(conn);
        }
        self.active_connections.deinit(allocator);

        // Note: TCP sockets are explicitly closed via tcp.close() when connections close
        // Server socket cleanup happens when server.close() completes

        // Free self will be done by caller
    }
};

/// Represents an active TCP connection (from accept() or connect())
pub const ConnectionContext = struct {
    runtime: *Runtime,
    tcp: xev.TCP,
    js_object: c.JSObjectRef, // JS Connection object wrapping this context (GC-protected)

    // JavaScript handlers (all GC-protected, copied from server or provided directly)
    handler_data: c.JSObjectRef, // Required: data(connection, data)
    handler_open: ?c.JSObjectRef, // Optional: open(connection)
    handler_close: ?c.JSObjectRef, // Optional: close(connection)
    handler_drain: ?c.JSObjectRef, // Optional: drain(connection)
    handler_error: ?c.JSObjectRef, // Optional: error(connection, error)

    // Client-only handlers (only for connections from Zap.connect)
    handler_connect_error: ?c.JSObjectRef, // Optional: connectError(connection, error)
    handler_end: ?c.JSObjectRef, // Optional: end(connection)
    handler_timeout: ?c.JSObjectRef, // Optional: timeout(connection)

    // User data (socket.data property, accessible from JS)
    user_data: c.JSValueRef, // GC-protected, mutable from JS (initialized to undefined)

    // Connection state
    is_client: bool, // true = from connect(), false = from accept()
    server_ctx: ?*ServerContext, // Parent server (null if client connection)

    // I/O state
    read_buffer: []u8, // Heap-allocated 64KB buffer, reused for all reads
    read_completion: xev.Completion = .{}, // Reused via .rearm for read loop
    read_cancel_completion: xev.Completion = .{}, // For canceling read operations
    write_queue: xev.WriteQueue = .{}, // Per-connection queue for ordered writes
    shutdown_completion: xev.Completion = .{}, // One-shot completion for shutdown
    close_completion: xev.Completion = .{}, // For explicit socket close
    reading: bool = false, // Read operation is active
    closing: bool = false, // Shutdown has been initiated
    closed: bool = false, // Connection is fully closed

    pub fn deinit(self: *ConnectionContext) void {
        const allocator = self.runtime.allocator;
        const ctx = self.runtime.engine.ctx;

        // Note: Read completion is cancelled via loop.cancel() when connection.close() is called
        // This allows connections to be force-closed immediately

        // Unprotect js_object from GC
        c.JSValueUnprotect(ctx, self.js_object);
        self.runtime.protected_count -= 1;

        // Unprotect all handlers from GC
        c.JSValueUnprotect(ctx, self.handler_data);
        var handler_count: usize = 1; // handler_data is required
        if (self.handler_open) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }
        if (self.handler_close) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }
        if (self.handler_drain) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }
        if (self.handler_error) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }

        // Client-only handlers
        if (self.handler_connect_error) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }
        if (self.handler_end) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }
        if (self.handler_timeout) |h| {
            c.JSValueUnprotect(ctx, h);
            handler_count += 1;
        }

        self.runtime.protected_count -= handler_count;

        // Unprotect user_data from GC
        c.JSValueUnprotect(ctx, self.user_data);
        self.runtime.protected_count -= 1;

        // Free 64KB read buffer
        allocator.free(self.read_buffer);

        // Note: TCP socket is explicitly closed via tcp.close() after shutdown completes
        // See tcp_close_callback for socket close logic

        // Remove from server's active_connections list (if server connection)
        if (self.server_ctx) |server| {
            for (server.active_connections.items, 0..) |conn, i| {
                if (conn == self) {
                    _ = server.active_connections.swapRemove(i);
                    break;
                }
            }
            // Check if server close is complete after removing this connection
            check_server_close_complete(server);
        }

        // Free self will be done by caller
    }
};

/// Context for async connect operation (temporary, freed after Promise resolves/rejects)
pub const ConnectContext = struct {
    connection_ctx: *ConnectionContext, // The connection being established
    completion: xev.Completion = .{}, // One-shot completion
    promise_resolve: c.JSObjectRef, // GC-protected
    promise_reject: c.JSObjectRef, // GC-protected
    timeout_timer: ?xev.Timer = null, // Optional timeout timer
    timeout_completion: xev.Completion = .{}, // Timeout timer completion
    timed_out: bool = false, // Set to true if timeout fires
    connected: bool = false, // Set to true if connection succeeds
};

/// Context for async write operation
pub const WriteContext = struct {
    connection_ctx: *ConnectionContext, // Owner connection
    data: []u8, // Owned write buffer (freed on completion)
};

/// Context for async shutdown operation
pub const ShutdownContext = struct {
    connection_ctx: *ConnectionContext, // Connection being shut down
    completion: xev.Completion = .{}, // One-shot completion
};

// Helper functions

/// Helper to set a JavaScript exception with a formatted error message
fn set_error(ctx: c.JSContextRef, exception: [*c]c.JSValueRef, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrintZ(&buf, fmt, args) catch "Unknown error";
    exception.* = bindings.exception_from(ctx, msg);
}

/// Extract a handler function from a JS object property
/// Returns null if the property doesn't exist or is not a function
fn get_handler(ctx: c.JSContextRef, obj: c.JSObjectRef, name: []const u8) ?c.JSObjectRef {
    var exception: c.JSValueRef = null;
    const prop_name = c.JSStringCreateWithUTF8CString(name.ptr);
    defer c.JSStringRelease(prop_name);

    const value = c.JSObjectGetProperty(ctx, obj, prop_name, &exception);
    if (exception != null or value == null) return null;

    if (!c.JSValueIsObject(ctx, value)) return null;
    const obj_value = c.JSValueToObject(ctx, value, &exception);
    if (exception != null) return null;

    if (!c.JSObjectIsFunction(ctx, obj_value)) return null;

    return obj_value;
}

/// Extract required handler function from a JS object property
/// Returns error if the property doesn't exist or is not a function
fn get_required_handler(ctx: c.JSContextRef, obj: c.JSObjectRef, name: []const u8) !c.JSObjectRef {
    return get_handler(ctx, obj, name) orelse error.MissingRequiredHandler;
}

/// Parse hostname and port from JS config object into std.net.Address
fn parse_address(ctx: c.JSContextRef, config: c.JSObjectRef) !std.net.Address {
    var exception: c.JSValueRef = null;

    // Get hostname
    const hostname_name = c.JSStringCreateWithUTF8CString("hostname");
    defer c.JSStringRelease(hostname_name);
    const hostname_value = c.JSObjectGetProperty(ctx, config, hostname_name, &exception);
    if (exception != null) return error.InvalidConfig;

    const hostname_str = c.JSValueToStringCopy(ctx, hostname_value, &exception);
    if (exception != null) return error.InvalidConfig;
    defer c.JSStringRelease(hostname_str);

    const hostname_len = c.JSStringGetMaximumUTF8CStringSize(hostname_str);
    const hostname_buf = try std.heap.page_allocator.alloc(u8, hostname_len);
    defer std.heap.page_allocator.free(hostname_buf);
    _ = c.JSStringGetUTF8CString(hostname_str, hostname_buf.ptr, hostname_len);
    const hostname = std.mem.sliceTo(hostname_buf, 0);

    // Get port
    const port_name = c.JSStringCreateWithUTF8CString("port");
    defer c.JSStringRelease(port_name);
    const port_value = c.JSObjectGetProperty(ctx, config, port_name, &exception);
    if (exception != null) return error.InvalidConfig;

    const port_num = c.JSValueToNumber(ctx, port_value, &exception);
    if (exception != null) return error.InvalidConfig;
    const port = @as(u16, @intFromFloat(port_num));

    // Parse address
    return std.net.Address.parseIp(hostname, port) catch error.InvalidAddress;
}

/// Get the socket config object from the main config
fn get_socket_config(ctx: c.JSContextRef, config: c.JSObjectRef) !c.JSObjectRef {
    var exception: c.JSValueRef = null;
    const socket_name = c.JSStringCreateWithUTF8CString("socket");
    defer c.JSStringRelease(socket_name);

    const socket_value = c.JSObjectGetProperty(ctx, config, socket_name, &exception);
    if (exception != null or socket_value == null) return error.MissingSocketConfig;

    if (!c.JSValueIsObject(ctx, socket_value)) return error.InvalidSocketConfig;
    const socket_obj = c.JSValueToObject(ctx, socket_value, &exception);
    if (exception != null) return error.InvalidSocketConfig;

    return socket_obj;
}

/// Check if server close is complete and invoke callback if ready
/// Called when connections are removed from active_connections list
fn check_server_close_complete(server_ctx: *ServerContext) void {
    // Only proceed if server is in closing state
    if (!server_ctx.closing) return;

    // Check if all connections have been closed
    if (server_ctx.active_connections.items.len > 0) return;

    const runtime = server_ctx.runtime;
    const ctx = runtime.engine.ctx;

    // All connections closed - invoke close callback if provided
    if (server_ctx.close_callback) |callback| {
        const args = [_]c.JSValueRef{};
        var exception: c.JSValueRef = null;
        _ = c.JSObjectCallAsFunction(
            ctx,
            callback,
            null,
            0,
            &args,
            &exception,
        );
        if (exception != null) {
            runtime.engine.report_exception(runtime.allocator, exception);
        }

        // Unprotect callback from GC
        c.JSValueUnprotect(ctx, callback);
        runtime.protected_count -= 1;
        server_ctx.close_callback = null;
    }

    // Decrement TCP handle ref count if still referenced
    if (server_ctx.referenced) {
        runtime.active_tcp_handles -= 1;
        server_ctx.referenced = false;
    }

    // Note: ServerContext cleanup is deferred to Runtime.deinit() to avoid
    // use-after-free issues if JavaScript still holds a reference to the server object.
    // The server is now fully closed (no active connections), and Runtime.deinit()
    // will properly free it and unprotect all GC values.
}

// ArrayBuffer deallocator for zero-copy transfer

/// Deallocator context for ArrayBuffers
const ArrayBufferDeallocatorContext = struct {
    allocator: std.mem.Allocator,
    ptr: [*]u8,
    len: usize,
};

/// Deallocator callback called by JSC when ArrayBuffer is GC'd
fn array_buffer_deallocator(
    bytes: ?*anyopaque,
    deallocator_context: ?*anyopaque,
) callconv(.c) void {
    if (deallocator_context) |ctx_ptr| {
        const dealloc_ctx = @as(*ArrayBufferDeallocatorContext, @ptrCast(@alignCast(ctx_ptr)));
        const slice = dealloc_ctx.ptr[0..dealloc_ctx.len];
        dealloc_ctx.allocator.free(slice);
        dealloc_ctx.allocator.destroy(dealloc_ctx);
    } else if (bytes) |b| {
        // Fallback: if no context, just use the pointer directly
        // This shouldn't happen in our code but handle it gracefully
        const ptr = @as([*]u8, @ptrCast(@alignCast(b)));
        std.heap.page_allocator.free(ptr[0..0]); // Can't free without knowing size
    }
}

// libxev callbacks

/// Accept callback - handles new client connections
fn accept_callback(
    ud: ?*ServerContext,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.AcceptError!xev.TCP,
) xev.CallbackAction {
    const server_ctx = ud.?;

    // Check if server has been stopped
    if (!server_ctx.active) {
        return .disarm;
    }

    const runtime = server_ctx.runtime;
    const allocator = runtime.allocator;
    const ctx = runtime.engine.ctx;
    var exception: c.JSValueRef = null;

    // Handle accept errors
    const client_tcp = r catch |err| {
        // Log error and continue accepting if still active
        std.debug.print("Accept error: {}\n", .{err});
        if (!server_ctx.active) return .disarm;
        return .rearm;
    };

    // Create ConnectionContext for the new client
    const conn_ctx = allocator.create(ConnectionContext) catch {
        // Note: client_tcp will be cleaned up by libxev when it goes out of scope
        // Log error and continue accepting
        std.debug.print("Failed to allocate ConnectionContext\n", .{});
        return .rearm;
    };

    // Allocate 64KB read buffer
    const read_buffer = allocator.alloc(u8, 64 * 1024) catch {
        allocator.destroy(conn_ctx);
        return .rearm;
    };

    // Create JS Connection object with data property
    const conn_class = create_connection_class();
    defer c.JSClassRelease(conn_class);
    const conn_obj = c.JSObjectMake(ctx, conn_class, conn_ctx);

    // Add write() method to connection
    const write_fn = runtime.engine.create_function("write", connection_write_callback);
    const write_name = c.JSStringCreateWithUTF8CString("write");
    defer c.JSStringRelease(write_name);
    c.JSObjectSetProperty(ctx, conn_obj, write_name, write_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, &exception);

    // Add close() method to connection
    const close_fn = runtime.engine.create_function("close", connection_close_callback);
    const close_name = c.JSStringCreateWithUTF8CString("close");
    defer c.JSStringRelease(close_name);
    c.JSObjectSetProperty(ctx, conn_obj, close_name, close_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, &exception);

    // Protect JS object from GC
    c.JSValueProtect(ctx, conn_obj);
    runtime.protected_count += 1;

    // Copy handlers from server (reference, not deep copy)
    c.JSValueProtect(ctx, server_ctx.handler_data);
    var handler_count: usize = 1;
    if (server_ctx.handler_open) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (server_ctx.handler_close) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (server_ctx.handler_drain) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (server_ctx.handler_error) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    runtime.protected_count += handler_count;

    // Initialize user_data to undefined and protect it
    const user_data = c.JSValueMakeUndefined(ctx);
    c.JSValueProtect(ctx, user_data);
    runtime.protected_count += 1;

    // Initialize ConnectionContext
    conn_ctx.* = ConnectionContext{
        .runtime = runtime,
        .tcp = client_tcp,
        .js_object = conn_obj,
        .handler_data = server_ctx.handler_data,
        .handler_open = server_ctx.handler_open,
        .handler_close = server_ctx.handler_close,
        .handler_drain = server_ctx.handler_drain,
        .handler_error = server_ctx.handler_error,
        .handler_connect_error = null,
        .handler_end = null,
        .handler_timeout = null,
        .user_data = user_data,
        .is_client = false,
        .server_ctx = server_ctx,
        .read_buffer = read_buffer,
    };

    // Add to server's active connections list
    server_ctx.active_connections.append(allocator, conn_ctx) catch {
        // Cleanup on error
        conn_ctx.deinit();
        allocator.destroy(conn_ctx);
        return .rearm;
    };

    // Call handler_open if provided
    if (server_ctx.handler_open) |handler| {
        const args = [_]c.JSValueRef{conn_obj};
        exception = null;
        _ = c.JSObjectCallAsFunction(
            ctx,
            handler,
            null,
            args.len,
            &args,
            &exception,
        );
        if (exception != null) {
            // TODO: Handle exception
        }
    }

    // Start read loop
    start_read(conn_ctx);

    // Continue accepting if server is still active
    if (!server_ctx.active) return .disarm;
    return .rearm;
}

/// Start accepting connections
fn start_accept(server_ctx: *ServerContext) void {
    server_ctx.tcp.accept(
        &server_ctx.runtime.loop,
        &server_ctx.accept_completion,
        ServerContext,
        server_ctx,
        accept_callback,
    );
}

/// Read callback - handles data received from connection
fn read_callback(
    ud: ?*ConnectionContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    buf: xev.ReadBuffer,
    r: xev.ReadError!usize,
) xev.CallbackAction {
    const conn_ctx = ud.?;
    const runtime = conn_ctx.runtime;
    const ctx = runtime.engine.ctx;

    const n = r catch |err| switch (err) {
        error.EOF => {
            // Connection closed by peer (graceful)
            conn_ctx.reading = false;

            // Call handler_end for client connections, handler_close for server connections
            const handler = if (conn_ctx.is_client and conn_ctx.handler_end != null)
                conn_ctx.handler_end.?
            else if (conn_ctx.handler_close != null)
                conn_ctx.handler_close.?
            else
                null;

            if (handler) |h| {
                const args = [_]c.JSValueRef{conn_ctx.js_object};
                var exception: c.JSValueRef = null;
                _ = c.JSObjectCallAsFunction(ctx, h, null, args.len, &args, &exception);
                if (exception != null) {
                    runtime.engine.report_exception(runtime.allocator, exception);
                }
            }

            // Connection closed by peer (EOF) - socket will be cleaned up via close callback
            // or during connection deinit
            return .disarm;
        },
        error.Canceled => {
            // Read was canceled
            conn_ctx.reading = false;
            return .disarm;
        },
        else => {
            // Other errors
            conn_ctx.reading = false;

            if (conn_ctx.handler_error) |handler| {
                // Create error object
                const error_msg = std.fmt.allocPrint(runtime.allocator, "Read error: {}", .{err}) catch "Read error";
                defer runtime.allocator.free(error_msg);

                const error_str = c.JSStringCreateWithUTF8CString(error_msg.ptr);
                defer c.JSStringRelease(error_str);
                const error_value = c.JSValueMakeString(ctx, error_str);

                const args = [_]c.JSValueRef{ conn_ctx.js_object, error_value };
                var exception: c.JSValueRef = null;
                _ = c.JSObjectCallAsFunction(ctx, handler, null, args.len, &args, &exception);
                if (exception != null) {
                    runtime.engine.report_exception(runtime.allocator, exception);
                }
            } else {
                // No error handler - log to stderr
                std.debug.print("TCP read error: {}\n", .{err});
            }

            // Read error occurred - socket will be cleaned up via close callback
            // or during connection deinit
            return .disarm;
        },
    };

    if (n == 0) {
        // Zero-length read, should not happen but handle gracefully
        return .rearm;
    }

    // Extract actual data received
    const data = buf.slice[0..n];

    // Create ArrayBuffer with zero-copy (transfer ownership to JS)
    const data_copy = runtime.allocator.dupe(u8, data) catch {
        // Memory allocation failed, skip this data and continue
        return .rearm;
    };

    // Create deallocator context for zero-copy
    const dealloc_ctx = runtime.allocator.create(ArrayBufferDeallocatorContext) catch {
        runtime.allocator.free(data_copy);
        return .rearm;
    };
    dealloc_ctx.* = ArrayBufferDeallocatorContext{
        .allocator = runtime.allocator,
        .ptr = data_copy.ptr,
        .len = data_copy.len,
    };

    const array_buffer = c.JSObjectMakeArrayBufferWithBytesNoCopy(
        ctx,
        data_copy.ptr,
        data_copy.len,
        array_buffer_deallocator,
        dealloc_ctx,
        null,
    );

    // Call handler_data with connection and ArrayBuffer
    const args = [_]c.JSValueRef{ conn_ctx.js_object, array_buffer };
    var exception: c.JSValueRef = null;
    _ = c.JSObjectCallAsFunction(
        ctx,
        conn_ctx.handler_data,
        null,
        args.len,
        &args,
        &exception,
    );
    if (exception != null) {
        // TODO: Handle exception
    }

    // Continue reading
    return .rearm;
}

/// Start reading from connection
fn start_read(conn_ctx: *ConnectionContext) void {
    conn_ctx.reading = true;
    conn_ctx.tcp.read(
        &conn_ctx.runtime.loop,
        &conn_ctx.read_completion,
        .{ .slice = conn_ctx.read_buffer },
        ConnectionContext,
        conn_ctx,
        read_callback,
    );
}

/// Write callback - handles write completion
fn write_callback(
    ud: ?*WriteContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const write_ctx = ud.?;
    const conn_ctx = write_ctx.connection_ctx;
    const runtime = conn_ctx.runtime;
    const allocator = runtime.allocator;

    // Free write buffer
    allocator.free(write_ctx.data);

    // Check for write errors
    _ = r catch |err| {
        std.debug.print("TCP write error: {}\n", .{err});
        // TODO: Call error handler if available
        allocator.destroy(write_ctx);
        return .disarm;
    };

    // Free WriteContext
    allocator.destroy(write_ctx);

    // TODO: Check if write queue is empty and call handler_drain if needed

    return .disarm;
}

/// Callback for TCP socket close completion
fn tcp_close_callback(
    ud: ?*ConnectionContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    r: xev.CloseError!void,
) xev.CallbackAction {
    const conn_ctx = ud.?;
    const runtime = conn_ctx.runtime;
    const ctx = runtime.engine.ctx;

    // Check for close errors
    r catch |err| {
        std.debug.print("TCP close error: {}\n", .{err});
        // Continue with cleanup even on error
    };

    // Mark as closed
    conn_ctx.closed = true;

    // Call handler_close if provided
    if (conn_ctx.handler_close) |handler| {
        const args = [_]c.JSValueRef{conn_ctx.js_object};
        var exception: c.JSValueRef = null;
        _ = c.JSObjectCallAsFunction(ctx, handler, null, args.len, &args, &exception);
        if (exception != null) {
            runtime.engine.report_exception(runtime.allocator, exception);
        }
    }

    return .disarm;
}

/// Callback for shutdown completion
fn shutdown_callback(
    ud: ?*ConnectionContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    r: xev.ShutdownError!void,
) xev.CallbackAction {
    const conn_ctx = ud.?;
    const runtime = conn_ctx.runtime;
    const ctx = runtime.engine.ctx;

    // Check for shutdown errors
    r catch |err| {
        std.debug.print("TCP shutdown error: {}\n", .{err});
        if (conn_ctx.handler_error) |handler| {
            const error_msg = std.fmt.allocPrint(runtime.allocator, "Shutdown error: {}", .{err}) catch "Shutdown error";
            defer runtime.allocator.free(error_msg);

            const error_str = c.JSStringCreateWithUTF8CString(error_msg.ptr);
            defer c.JSStringRelease(error_str);
            const error_value = c.JSValueMakeString(ctx, error_str);

            const args = [_]c.JSValueRef{ conn_ctx.js_object, error_value };
            var exception: c.JSValueRef = null;
            _ = c.JSObjectCallAsFunction(ctx, handler, null, args.len, &args, &exception);
            if (exception != null) {
                runtime.engine.report_exception(runtime.allocator, exception);
            }
        }
    };

    // Now explicitly close the socket
    conn_ctx.tcp.close(
        &runtime.loop,
        &conn_ctx.close_completion,
        ConnectionContext,
        conn_ctx,
        tcp_close_callback,
    );

    return .disarm;
}

// JS Bindings

/// Getter for connection.data property
fn connection_data_getter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    _: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const conn_ctx = c.JSObjectGetPrivate(object);
    if (conn_ctx == null) return c.JSValueMakeUndefined(ctx);

    const connection: *ConnectionContext = @ptrCast(@alignCast(conn_ctx));
    return connection.user_data;
}

/// Setter for connection.data property
fn connection_data_setter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    value: c.JSValueRef,
    _: [*c]c.JSValueRef,
) callconv(.c) bool {
    const conn_ctx = c.JSObjectGetPrivate(object);
    if (conn_ctx == null) return false;

    const connection: *ConnectionContext = @ptrCast(@alignCast(conn_ctx));

    // Unprotect old value
    c.JSValueUnprotect(ctx, connection.user_data);

    // Protect new value
    c.JSValueProtect(ctx, value);

    // Update user_data
    connection.user_data = value;

    return true; // Property was set successfully
}

/// Creates the Server class for TCP servers
fn create_server_class() c.JSClassRef {
    var class_def = std.mem.zeroes(c.JSClassDefinition);
    class_def.version = 0;
    class_def.attributes = c.kJSClassAttributeNone;
    class_def.className = "Server";

    return c.JSClassCreate(&class_def);
}

/// Creates the Connection class with data property getter/setter
fn create_connection_class() c.JSClassRef {
    const static_values = [_]c.JSStaticValue{
        c.JSStaticValue{
            .name = "data",
            .getProperty = connection_data_getter,
            .setProperty = connection_data_setter,
            .attributes = c.kJSPropertyAttributeNone,
        },
        c.JSStaticValue{
            .name = null,
            .getProperty = null,
            .setProperty = null,
            .attributes = 0,
        },
    };

    var class_def = std.mem.zeroes(c.JSClassDefinition);
    class_def.version = 0;
    class_def.attributes = c.kJSClassAttributeNone;
    class_def.className = "Connection";
    class_def.staticValues = &static_values;

    return c.JSClassCreate(&class_def);
}

/// connection.write() callback
fn connection_write_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    argument_count: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argument_count != 1) {
        set_error(ctx, exception, "connection.write() requires 1 argument (data), got {d}", .{argument_count});
        return c.JSValueMakeNumber(ctx, 0);
    }

    const conn_ctx = @as(*ConnectionContext, @ptrCast(@alignCast(c.JSObjectGetPrivate(this_object))));
    const runtime = conn_ctx.runtime;
    const allocator = runtime.allocator;

    const data_value = arguments[0];

    // Convert JS value to bytes
    var data_bytes: []u8 = undefined;

    if (c.JSValueIsString(ctx, data_value)) {
        // Handle string
        const js_string = c.JSValueToStringCopy(ctx, data_value, exception);
        if (exception.* != null) return c.JSValueMakeNumber(ctx, 0);
        defer c.JSStringRelease(js_string);

        const max_len = c.JSStringGetMaximumUTF8CStringSize(js_string);
        const buffer = allocator.alloc(u8, max_len) catch |err| {
            set_error(ctx, exception, "Failed to allocate string buffer: {s}", .{@errorName(err)});
            return c.JSValueMakeNumber(ctx, 0);
        };
        errdefer allocator.free(buffer);

        const actual_len = c.JSStringGetUTF8CString(js_string, buffer.ptr, max_len);
        const actual_data = buffer[0 .. actual_len - 1]; // Exclude null terminator

        // Reallocate to exact size to avoid free mismatch
        data_bytes = allocator.dupe(u8, actual_data) catch |err| {
            allocator.free(buffer);
            set_error(ctx, exception, "Failed to copy string data: {s}", .{@errorName(err)});
            return c.JSValueMakeNumber(ctx, 0);
        };
        allocator.free(buffer);
    } else if (c.JSValueIsObject(ctx, data_value)) {
        // Assume ArrayBuffer or TypedArray
        const obj = c.JSValueToObject(ctx, data_value, exception);
        if (exception.* != null) return c.JSValueMakeNumber(ctx, 0);

        // Try to get as ArrayBuffer
        const byte_len = c.JSObjectGetArrayBufferByteLength(ctx, obj, exception);
        if (exception.* != null) return c.JSValueMakeNumber(ctx, 0);

        const bytes_ptr = c.JSObjectGetArrayBufferBytesPtr(ctx, obj, exception);
        if (exception.* != null or bytes_ptr == null) {
            set_error(ctx, exception, "Failed to get ArrayBuffer data", .{});
            return c.JSValueMakeNumber(ctx, 0);
        }

        // Copy the data
        const src_slice = @as([*]u8, @ptrCast(bytes_ptr))[0..byte_len];
        data_bytes = allocator.dupe(u8, src_slice) catch |err| {
            set_error(ctx, exception, "Failed to allocate write buffer: {s}", .{@errorName(err)});
            return c.JSValueMakeNumber(ctx, 0);
        };
    } else {
        set_error(ctx, exception, "connection.write() requires string or ArrayBuffer", .{});
        return c.JSValueMakeNumber(ctx, 0);
    }

    const bytes_len = data_bytes.len;

    // Create WriteContext
    const write_ctx = allocator.create(WriteContext) catch |err| {
        allocator.free(data_bytes);
        set_error(ctx, exception, "Failed to allocate write context: {s}", .{@errorName(err)});
        return c.JSValueMakeNumber(ctx, 0);
    };
    write_ctx.* = WriteContext{
        .connection_ctx = conn_ctx,
        .data = data_bytes,
    };

    // Create WriteRequest
    const write_req = allocator.create(xev.WriteRequest) catch |err| {
        allocator.free(data_bytes);
        allocator.destroy(write_ctx);
        set_error(ctx, exception, "Failed to allocate write request: {s}", .{@errorName(err)});
        return c.JSValueMakeNumber(ctx, 0);
    };

    // Submit write using queueWrite for guaranteed full write
    conn_ctx.tcp.queueWrite(
        &runtime.loop,
        &conn_ctx.write_queue,
        write_req,
        .{ .slice = data_bytes },
        WriteContext,
        write_ctx,
        write_callback,
    );

    // Return number of bytes queued
    return c.JSValueMakeNumber(ctx, @floatFromInt(bytes_len));
}

/// Read cancel callback - fires when read cancellation completes
fn read_cancel_callback(
    _: ?*ConnectionContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.CancelError!void,
) xev.CallbackAction {
    // Read cancellation complete - nothing more to do
    // The original read_callback will have fired with error.Canceled
    return .disarm;
}

/// connection.close() callback
fn connection_close_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    _: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const conn_ctx = @as(*ConnectionContext, @ptrCast(@alignCast(c.JSObjectGetPrivate(this_object))));

    // Check if already closing or closed
    if (conn_ctx.closing or conn_ctx.closed) {
        return c.JSValueMakeUndefined(ctx);
    }

    // Mark as closing
    conn_ctx.closing = true;

    // Cancel pending read if active
    if (conn_ctx.reading) {
        conn_ctx.runtime.loop.cancel(
            &conn_ctx.read_completion,
            &conn_ctx.read_cancel_completion,
            ConnectionContext,
            conn_ctx,
            read_cancel_callback,
        );
    }

    // Initiate shutdown (shuts down writer side)
    conn_ctx.tcp.shutdown(
        &conn_ctx.runtime.loop,
        &conn_ctx.shutdown_completion,
        ConnectionContext,
        conn_ctx,
        shutdown_callback,
    );

    return c.JSValueMakeUndefined(ctx);
}

/// Accept cancel callback - fires when accept cancellation completes
fn accept_cancel_callback(
    _: ?*ServerContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.CancelError!void,
) xev.CallbackAction {
    // Accept cancellation complete - nothing more to do
    // The original accept_callback will have fired with its completion already
    return .disarm;
}

/// server.stop() callback
fn server_stop_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    argument_count: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const server_ctx_ptr = c.JSObjectGetPrivate(this_object);
    if (server_ctx_ptr == null) {
        set_error(ctx, exception, "Internal error: server context is null", .{});
        return c.JSValueMakeUndefined(ctx);
    }
    const server_ctx = @as(*ServerContext, @ptrCast(@alignCast(server_ctx_ptr)));

    // Parse optional closeActiveConnections parameter (default: false)
    var close_active_connections = false;
    if (argument_count > 0) {
        close_active_connections = c.JSValueToBoolean(ctx, arguments[0]);
    }

    // Stop accepting new connections
    server_ctx.active = false;

    // Cancel the pending accept completion to allow event loop to exit
    server_ctx.runtime.loop.cancel(
        &server_ctx.accept_completion,
        &server_ctx.accept_cancel_completion,
        ServerContext,
        server_ctx,
        accept_cancel_callback,
    );

    // Close active connections if requested
    if (close_active_connections) {
        // Create a copy of the connections list to avoid modification during iteration
        const allocator = server_ctx.runtime.allocator;
        const connections = allocator.alloc(*ConnectionContext, server_ctx.active_connections.items.len) catch {
            exception.* = c.JSValueMakeNull(ctx);
            return c.JSValueMakeUndefined(ctx);
        };
        defer allocator.free(connections);

        @memcpy(connections, server_ctx.active_connections.items);

        // Gracefully shutdown each connection
        for (connections) |conn| {
            // Skip if already closing or closed
            if (conn.closing or conn.closed) continue;

            // Mark as closing and initiate shutdown
            conn.closing = true;
            conn.tcp.shutdown(
                &conn.runtime.loop,
                &conn.shutdown_completion,
                ConnectionContext,
                conn,
                shutdown_callback,
            );
        }
    }

    return c.JSValueMakeUndefined(ctx);
}

/// server.unref() callback
fn server_unref_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const server_ctx_ptr = c.JSObjectGetPrivate(this_object);
    if (server_ctx_ptr == null) {
        set_error(ctx, exception, "Internal error: server context is null", .{});
        return c.JSValueMakeUndefined(ctx);
    }
    const server_ctx = @as(*ServerContext, @ptrCast(@alignCast(server_ctx_ptr)));

    // If currently referenced, decrement runtime ref count
    if (server_ctx.referenced) {
        server_ctx.referenced = false;
        server_ctx.runtime.active_tcp_handles -= 1;
    }

    return c.JSValueMakeUndefined(ctx);
}

/// server.close([callback]) callback
/// Stops accepting connections and optionally waits for all connections to close
fn server_close_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    argument_count: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const server_ctx_ptr = c.JSObjectGetPrivate(this_object);
    if (server_ctx_ptr == null) {
        set_error(ctx, exception, "Internal error: server context is null", .{});
        return c.JSValueMakeUndefined(ctx);
    }
    const server_ctx = @as(*ServerContext, @ptrCast(@alignCast(server_ctx_ptr)));

    // Check if already closing
    if (server_ctx.closing) {
        return c.JSValueMakeUndefined(ctx);
    }

    // Mark as closing
    server_ctx.closing = true;

    // Stop accepting new connections
    server_ctx.active = false;

    // Cancel the pending accept completion
    server_ctx.runtime.loop.cancel(
        &server_ctx.accept_completion,
        &server_ctx.accept_cancel_completion,
        ServerContext,
        server_ctx,
        accept_cancel_callback,
    );

    // Extract optional callback
    var callback: ?c.JSObjectRef = null;
    if (argument_count > 0 and !c.JSValueIsUndefined(ctx, arguments[0])) {
        if (c.JSValueIsObject(ctx, arguments[0])) {
            const callback_obj = c.JSValueToObject(ctx, arguments[0], exception);
            if (exception.* != null) return c.JSValueMakeUndefined(ctx);
            if (c.JSObjectIsFunction(ctx, callback_obj)) {
                callback = callback_obj;
                // Protect callback from GC
                c.JSValueProtect(ctx, callback_obj);
                server_ctx.runtime.protected_count += 1;
                server_ctx.close_callback = callback;
            }
        }
    }

    // Close all active connections
    const allocator = server_ctx.runtime.allocator;
    const connections = allocator.alloc(*ConnectionContext, server_ctx.active_connections.items.len) catch {
        exception.* = c.JSValueMakeNull(ctx);
        return c.JSValueMakeUndefined(ctx);
    };
    defer allocator.free(connections);

    @memcpy(connections, server_ctx.active_connections.items);

    // Gracefully shutdown each connection
    for (connections) |conn| {
        // Skip if already closing or closed
        if (conn.closing or conn.closed) continue;

        // Mark as closing and initiate shutdown
        conn.closing = true;
        conn.tcp.shutdown(
            &conn.runtime.loop,
            &conn.shutdown_completion,
            ConnectionContext,
            conn,
            shutdown_callback,
        );
    }

    // Check if we're already done (no active connections)
    check_server_close_complete(server_ctx);

    return c.JSValueMakeUndefined(ctx);
}

/// Timeout callback - fires when connection timeout expires
fn connect_timeout_callback(
    ud: ?*ConnectContext,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    const connect_ctx = ud.?;

    // Check if we already connected (race condition)
    if (connect_ctx.connected) {
        return .disarm;
    }

    // Mark as timed out
    connect_ctx.timed_out = true;

    const conn_ctx = connect_ctx.connection_ctx;
    const runtime = conn_ctx.runtime;
    const ctx = runtime.engine.ctx;

    // Check for timer errors
    r catch |err| {
        std.debug.print("Timeout timer error: {}\n", .{err});
        return .disarm;
    };

    // Create timeout error message
    const error_str = c.JSStringCreateWithUTF8CString("Connection timeout");
    defer c.JSStringRelease(error_str);
    const error_value = c.JSValueMakeString(ctx, error_str);

    // Reject the Promise with timeout error
    const reject_args = [_]c.JSValueRef{error_value};
    var exception: c.JSValueRef = null;
    _ = c.JSObjectCallAsFunction(
        ctx,
        connect_ctx.promise_reject,
        null,
        reject_args.len,
        &reject_args,
        &exception,
    );

    // Unprotect promise resolver/rejecter
    c.JSValueUnprotect(ctx, connect_ctx.promise_resolve);
    c.JSValueUnprotect(ctx, connect_ctx.promise_reject);
    runtime.protected_count -= 2;

    // Call handler_timeout if provided
    if (conn_ctx.handler_timeout) |handler| {
        const handler_args = [_]c.JSValueRef{conn_ctx.js_object};
        exception = null;
        _ = c.JSObjectCallAsFunction(ctx, handler, null, handler_args.len, &handler_args, &exception);
    }

    // Cleanup connection (will be destroyed when connect_callback fires)
    // Don't destroy connect_ctx yet - let connect_callback handle it

    return .disarm;
}

/// Connect callback - handles connection establishment
fn connect_callback(
    ud: ?*ConnectContext,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.TCP,
    r: xev.ConnectError!void,
) xev.CallbackAction {
    const connect_ctx = ud.?;
    const conn_ctx = connect_ctx.connection_ctx;
    const runtime = conn_ctx.runtime;
    const allocator = runtime.allocator;
    const ctx = runtime.engine.ctx;

    // Check if we already timed out
    if (connect_ctx.timed_out) {
        // Timeout already handled, just cleanup
        allocator.destroy(connect_ctx);
        conn_ctx.deinit();
        allocator.destroy(conn_ctx);
        return .disarm;
    }

    // Mark as connected
    connect_ctx.connected = true;

    // Cancel timeout timer if it exists
    if (connect_ctx.timeout_timer) |*timer| {
        timer.deinit();
    }

    // Check for connection errors
    r catch |err| {
        // Connection failed - reject the Promise
        const error_msg = std.fmt.allocPrint(allocator, "Connection failed: {}", .{err}) catch "Connection failed";
        defer allocator.free(error_msg);

        const error_str = c.JSStringCreateWithUTF8CString(error_msg.ptr);
        defer c.JSStringRelease(error_str);
        const error_value = c.JSValueMakeString(ctx, error_str);

        // Call promise reject
        const reject_args = [_]c.JSValueRef{error_value};
        var exception: c.JSValueRef = null;
        _ = c.JSObjectCallAsFunction(
            ctx,
            connect_ctx.promise_reject,
            null,
            reject_args.len,
            &reject_args,
            &exception,
        );

        // Unprotect promise resolver/rejecter
        c.JSValueUnprotect(ctx, connect_ctx.promise_resolve);
        c.JSValueUnprotect(ctx, connect_ctx.promise_reject);
        runtime.protected_count -= 2;

        // Call handler_connect_error if provided
        if (conn_ctx.handler_connect_error) |handler| {
            const handler_args = [_]c.JSValueRef{ conn_ctx.js_object, error_value };
            exception = null;
            _ = c.JSObjectCallAsFunction(ctx, handler, null, handler_args.len, &handler_args, &exception);
        }

        // Cleanup
        allocator.destroy(connect_ctx);
        conn_ctx.deinit();
        allocator.destroy(conn_ctx);

        return .disarm;
    };

    // Connection successful - resolve the Promise with the connection object
    const resolve_args = [_]c.JSValueRef{conn_ctx.js_object};
    var exception: c.JSValueRef = null;
    _ = c.JSObjectCallAsFunction(
        ctx,
        connect_ctx.promise_resolve,
        null,
        resolve_args.len,
        &resolve_args,
        &exception,
    );

    // Unprotect promise resolver/rejecter
    c.JSValueUnprotect(ctx, connect_ctx.promise_resolve);
    c.JSValueUnprotect(ctx, connect_ctx.promise_reject);
    runtime.protected_count -= 2;

    // Free ConnectContext (no longer needed)
    allocator.destroy(connect_ctx);

    // Call handler_open if provided
    if (conn_ctx.handler_open) |handler| {
        const handler_args = [_]c.JSValueRef{conn_ctx.js_object};
        exception = null;
        _ = c.JSObjectCallAsFunction(ctx, handler, null, handler_args.len, &handler_args, &exception);
    }

    // Start read loop
    start_read(conn_ctx);

    return .disarm;
}

/// Zap.connect() callback
fn zap_connect_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argument_count: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argument_count != 1) {
        set_error(ctx, exception, "Zap.connect() requires 1 argument (config object), got {d}", .{argument_count});
        return c.JSValueMakeNull(ctx);
    }

    const runtime = Runtime.get_from_context(ctx).?;
    const allocator = runtime.allocator;

    // Parse config object
    const config_value = arguments[0];
    if (!c.JSValueIsObject(ctx, config_value)) {
        set_error(ctx, exception, "Zap.connect() requires a config object", .{});
        return c.JSValueMakeNull(ctx);
    }
    const config = c.JSValueToObject(ctx, config_value, exception);
    if (exception.* != null) return c.JSValueMakeNull(ctx);

    // Parse address
    const address = parse_address(ctx, config) catch |err| {
        set_error(ctx, exception, "Failed to parse address: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Get socket config
    const socket_config = get_socket_config(ctx, config) catch |err| {
        set_error(ctx, exception, "Missing or invalid 'socket' property: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Extract handlers (data is required, others are optional)
    const handler_data = get_required_handler(ctx, socket_config, "data") catch |err| {
        set_error(ctx, exception, "Missing required 'socket.data' handler: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };
    const handler_open = get_handler(ctx, socket_config, "open");
    const handler_close = get_handler(ctx, socket_config, "close");
    const handler_drain = get_handler(ctx, socket_config, "drain");
    const handler_error = get_handler(ctx, socket_config, "error");

    // Client-specific handlers
    const handler_connect_error = get_handler(ctx, socket_config, "connectError");
    const handler_end = get_handler(ctx, socket_config, "end");
    const handler_timeout = get_handler(ctx, socket_config, "timeout");

    // Extract optional timeout (in milliseconds)
    var timeout_ms: ?u64 = null;
    const timeout_name = c.JSStringCreateWithUTF8CString("timeout");
    defer c.JSStringRelease(timeout_name);
    const timeout_value = c.JSObjectGetProperty(ctx, config, timeout_name, exception);
    if (exception.* == null and timeout_value != null and !c.JSValueIsUndefined(ctx, timeout_value)) {
        const timeout_num = c.JSValueToNumber(ctx, timeout_value, exception);
        if (exception.* == null and timeout_num > 0) {
            timeout_ms = @intFromFloat(timeout_num);
        }
    }

    // Create Promise
    var promise_resolve: c.JSObjectRef = undefined;
    var promise_reject: c.JSObjectRef = undefined;
    const promise = c.JSObjectMakeDeferredPromise(ctx, &promise_resolve, &promise_reject, exception);
    if (exception.* != null) return c.JSValueMakeNull(ctx);

    // Protect promise resolver and rejecter from GC
    c.JSValueProtect(ctx, promise_resolve);
    c.JSValueProtect(ctx, promise_reject);
    runtime.protected_count += 2;

    // Create ConnectionContext
    const conn_ctx = allocator.create(ConnectionContext) catch |err| {
        // Unprotect promise resolver/rejecter
        c.JSValueUnprotect(ctx, promise_resolve);
        c.JSValueUnprotect(ctx, promise_reject);
        runtime.protected_count -= 2;
        set_error(ctx, exception, "Failed to allocate connection context: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Allocate 64KB read buffer
    const read_buffer = allocator.alloc(u8, 64 * 1024) catch |err| {
        c.JSValueUnprotect(ctx, promise_resolve);
        c.JSValueUnprotect(ctx, promise_reject);
        runtime.protected_count -= 2;
        allocator.destroy(conn_ctx);
        set_error(ctx, exception, "Failed to allocate read buffer: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Create JS Connection object with data property
    const conn_class = create_connection_class();
    defer c.JSClassRelease(conn_class);
    const conn_obj = c.JSObjectMake(ctx, conn_class, conn_ctx);

    // Add write() method to connection
    const write_fn = runtime.engine.create_function("write", connection_write_callback);
    const write_name = c.JSStringCreateWithUTF8CString("write");
    defer c.JSStringRelease(write_name);
    c.JSObjectSetProperty(ctx, conn_obj, write_name, write_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Add close() method to connection
    const close_fn = runtime.engine.create_function("close", connection_close_callback);
    const close_name = c.JSStringCreateWithUTF8CString("close");
    defer c.JSStringRelease(close_name);
    c.JSObjectSetProperty(ctx, conn_obj, close_name, close_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Protect JS object from GC
    c.JSValueProtect(ctx, conn_obj);
    runtime.protected_count += 1;

    // Protect handlers from GC
    c.JSValueProtect(ctx, handler_data);
    var handler_count: usize = 1;
    if (handler_open) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_close) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_drain) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_error) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_connect_error) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_end) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_timeout) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    runtime.protected_count += handler_count;

    // Initialize user_data to undefined and protect it
    const user_data = c.JSValueMakeUndefined(ctx);
    c.JSValueProtect(ctx, user_data);
    runtime.protected_count += 1;

    // Initialize TCP socket for client connection
    const tcp = xev.TCP.init(address) catch {
        // Cleanup on error
        c.JSValueUnprotect(ctx, promise_resolve);
        c.JSValueUnprotect(ctx, promise_reject);
        c.JSValueUnprotect(ctx, conn_obj);
        c.JSValueUnprotect(ctx, handler_data);
        c.JSValueUnprotect(ctx, user_data);
        if (handler_open) |h| c.JSValueUnprotect(ctx, h);
        if (handler_close) |h| c.JSValueUnprotect(ctx, h);
        if (handler_drain) |h| c.JSValueUnprotect(ctx, h);
        if (handler_error) |h| c.JSValueUnprotect(ctx, h);
        if (handler_connect_error) |h| c.JSValueUnprotect(ctx, h);
        if (handler_end) |h| c.JSValueUnprotect(ctx, h);
        if (handler_timeout) |h| c.JSValueUnprotect(ctx, h);
        runtime.protected_count -= (3 + handler_count);
        allocator.free(read_buffer);
        allocator.destroy(conn_ctx);
        exception.* = c.JSValueMakeNull(ctx);
        return c.JSValueMakeNull(ctx);
    };

    // Initialize ConnectionContext
    conn_ctx.* = ConnectionContext{
        .runtime = runtime,
        .tcp = tcp,
        .js_object = conn_obj,
        .handler_data = handler_data,
        .handler_open = handler_open,
        .handler_close = handler_close,
        .handler_drain = handler_drain,
        .handler_error = handler_error,
        .handler_connect_error = handler_connect_error,
        .handler_end = handler_end,
        .handler_timeout = handler_timeout,
        .user_data = user_data,
        .is_client = true,
        .server_ctx = null,
        .read_buffer = read_buffer,
    };

    // Create ConnectContext
    const connect_ctx = allocator.create(ConnectContext) catch {
        // Cleanup on error
        c.JSValueUnprotect(ctx, promise_resolve);
        c.JSValueUnprotect(ctx, promise_reject);
        runtime.protected_count -= 2;
        conn_ctx.deinit();
        allocator.destroy(conn_ctx);
        exception.* = c.JSValueMakeNull(ctx);
        return c.JSValueMakeNull(ctx);
    };
    connect_ctx.* = ConnectContext{
        .connection_ctx = conn_ctx,
        .promise_resolve = promise_resolve,
        .promise_reject = promise_reject,
    };

    // Start timeout timer if timeout is specified
    if (timeout_ms) |ms| {
        const timeout_timer = xev.Timer.init() catch {
            c.JSValueUnprotect(ctx, promise_resolve);
            c.JSValueUnprotect(ctx, promise_reject);
            runtime.protected_count -= 2;
            allocator.destroy(connect_ctx);
            conn_ctx.deinit();
            allocator.destroy(conn_ctx);
            exception.* = c.JSValueMakeNull(ctx);
            return c.JSValueMakeNull(ctx);
        };
        connect_ctx.timeout_timer = timeout_timer;

        // Run timeout timer (one-shot)
        timeout_timer.run(
            &runtime.loop,
            &connect_ctx.timeout_completion,
            ms,
            ConnectContext,
            connect_ctx,
            connect_timeout_callback,
        );
    }

    // Initiate connection
    tcp.connect(
        &runtime.loop,
        &connect_ctx.completion,
        address,
        ConnectContext,
        connect_ctx,
        connect_callback,
    );

    // Return Promise to JavaScript
    return promise;
}

/// Zap.listen() callback
fn zap_listen_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argument_count: usize,
    arguments: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argument_count != 1) {
        set_error(ctx, exception, "Zap.listen() requires 1 argument (config object), got {d}", .{argument_count});
        return c.JSValueMakeNull(ctx);
    }

    const runtime = Runtime.get_from_context(ctx).?;
    const allocator = runtime.allocator;

    // Parse config object
    const config_value = arguments[0];
    if (!c.JSValueIsObject(ctx, config_value)) {
        set_error(ctx, exception, "Zap.listen() requires a config object", .{});
        return c.JSValueMakeNull(ctx);
    }
    const config = c.JSValueToObject(ctx, config_value, exception);
    if (exception.* != null) return c.JSValueMakeNull(ctx);

    // Parse address
    const address = parse_address(ctx, config) catch |err| {
        set_error(ctx, exception, "Failed to parse address: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Get socket config
    const socket_config = get_socket_config(ctx, config) catch |err| {
        set_error(ctx, exception, "Missing or invalid 'socket' property: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Extract handlers (data is required, others are optional)
    const handler_data = get_required_handler(ctx, socket_config, "data") catch |err| {
        set_error(ctx, exception, "Missing required 'socket.data' handler: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };
    const handler_open = get_handler(ctx, socket_config, "open");
    const handler_close = get_handler(ctx, socket_config, "close");
    const handler_drain = get_handler(ctx, socket_config, "drain");
    const handler_error = get_handler(ctx, socket_config, "error");

    // Create ServerContext
    const server_ctx = allocator.create(ServerContext) catch |err| {
        set_error(ctx, exception, "Failed to allocate server context: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Initialize TCP socket
    const tcp = xev.TCP.init(address) catch |err| {
        allocator.destroy(server_ctx);
        set_error(ctx, exception, "Failed to initialize TCP socket: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Bind to address
    tcp.bind(address) catch |err| {
        allocator.destroy(server_ctx);
        set_error(ctx, exception, "Failed to bind to {any}:{d}: {s}", .{ address.in.sa.addr, address.getPort(), @errorName(err) });
        return c.JSValueMakeNull(ctx);
    };

    // Start listening (backlog = 128)
    tcp.listen(128) catch |err| {
        allocator.destroy(server_ctx);
        set_error(ctx, exception, "Failed to start listening: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Protect handlers from GC
    c.JSValueProtect(ctx, handler_data);
    var handler_count: usize = 1;
    if (handler_open) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_close) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_drain) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    if (handler_error) |h| {
        c.JSValueProtect(ctx, h);
        handler_count += 1;
    }
    runtime.protected_count += handler_count;

    // Initialize ServerContext (without js_object first)
    server_ctx.* = ServerContext{
        .runtime = runtime,
        .tcp = tcp,
        .bound_address = address,
        .js_object = undefined, // Will be set below
        .handler_data = handler_data,
        .handler_open = handler_open,
        .handler_close = handler_close,
        .handler_drain = handler_drain,
        .handler_error = handler_error,
        .active = true,
        .active_connections = std.ArrayList(*ConnectionContext){},
    };

    // Create JS Server object with class for private data
    const server_class = create_server_class();
    defer c.JSClassRelease(server_class);
    const server_obj = c.JSObjectMake(ctx, server_class, server_ctx);

    // Set js_object field now that server_obj exists
    server_ctx.js_object = server_obj;

    // Protect server object from GC
    c.JSValueProtect(ctx, server_obj);
    runtime.protected_count += 1;

    // Add server.port property
    const port_value = c.JSValueMakeNumber(ctx, @floatFromInt(address.getPort()));
    const port_name = c.JSStringCreateWithUTF8CString("port");
    defer c.JSStringRelease(port_name);
    c.JSObjectSetProperty(ctx, server_obj, port_name, port_value, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Add server.hostname property
    var hostname_buf: [256]u8 = undefined;
    const hostname_str = std.fmt.bufPrint(&hostname_buf, "{}", .{address.in.sa.addr}) catch "unknown";
    const hostname_js_str = c.JSStringCreateWithUTF8CString(hostname_str.ptr);
    defer c.JSStringRelease(hostname_js_str);
    const hostname_value = c.JSValueMakeString(ctx, hostname_js_str);
    const hostname_name = c.JSStringCreateWithUTF8CString("hostname");
    defer c.JSStringRelease(hostname_name);
    c.JSObjectSetProperty(ctx, server_obj, hostname_name, hostname_value, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Add server.stop() method
    const stop_fn = runtime.engine.create_function("stop", server_stop_callback);
    const stop_name = c.JSStringCreateWithUTF8CString("stop");
    defer c.JSStringRelease(stop_name);
    c.JSObjectSetProperty(ctx, server_obj, stop_name, stop_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Add server.close() method
    const close_fn = runtime.engine.create_function("close", server_close_callback);
    const close_name = c.JSStringCreateWithUTF8CString("close");
    defer c.JSStringRelease(close_name);
    c.JSObjectSetProperty(ctx, server_obj, close_name, close_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Add server.unref() method
    const unref_fn = runtime.engine.create_function("unref", server_unref_callback);
    const unref_name = c.JSStringCreateWithUTF8CString("unref");
    defer c.JSStringRelease(unref_name);
    c.JSObjectSetProperty(ctx, server_obj, unref_name, unref_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete, exception);

    // Increment ref count since server is referenced by default
    runtime.active_tcp_handles += 1;

    // Register server with runtime for lifecycle tracking
    runtime.register_server(server_ctx) catch |err| {
        // Failed to register - cleanup and return error
        runtime.active_tcp_handles -= 1;
        server_ctx.deinit();
        allocator.destroy(server_ctx);
        set_error(ctx, exception, "Failed to register server: {s}", .{@errorName(err)});
        return c.JSValueMakeNull(ctx);
    };

    // Start accepting connections
    start_accept(server_ctx);

    return server_obj;
}

/// Install TCP API on Runtime
/// Adds Zap.listen() and Zap.connect() to global Zap object
/// Installs TCP API functions on the Zap global object.
/// Adds Zap.listen() and Zap.connect() to the runtime.
pub fn install_tcp(engine: *Engine, zap_obj: c.JSObjectRef) !void {
    // Add Zap.listen function
    const listen_fn = engine.create_function("listen", zap_listen_callback);
    try engine.set_property(zap_obj, "listen", listen_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

    // Add Zap.connect function
    const connect_fn = engine.create_function("connect", zap_connect_callback);
    try engine.set_property(zap_obj, "connect", connect_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);
}
