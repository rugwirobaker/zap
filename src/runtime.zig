//! Runtime with direct libxev integration.
//!
//! This module provides a JavaScript runtime that uses libxev primitives directly.
//! Each setTimeout/setInterval creates an individual xev.Timer instance managed
//! via TimerContext. All I/O operations are submitted through centralized Runtime
//! methods for visibility and instrumentation.
//!
//! Key features:
//! - Individual xev.Timer per setTimeout/setInterval (proper libxev usage)
//! - Centralized I/O submission (submit_timer, submit_file_read, submit_file_write)
//! - Blocking run() and non-blocking tick() APIs
//! - Proper GC protection and cleanup

const std = @import("std");
const Allocator = std.mem.Allocator;
const xev = @import("xev");
const Engine = @import("engine.zig").Engine;
const bindings = @import("bindings.zig");
const c = bindings.c;
const file = @import("sys/file.zig");
const tcp = @import("sys/tcp.zig");
const timers = @import("timers.zig");
const TimerContext = timers.TimerContext;
const TimerCancelContext = timers.TimerCancelContext;

/// Runtime metadata
pub const Name = "Zap";
pub const Version = "0.1.0";
pub const Engine_Name = "JavaScriptCore";

/// JavaScript runtime with direct libxev integration.
/// Uses individual xev.Timer instances per setTimeout/setInterval operation.
/// Manages GC protection for JavaScript callbacks and arguments.
/// Owns and manages the event loop and threadpool for file operations.
pub const Runtime = struct {
    allocator: Allocator,
    loop: xev.Loop,
    threadpool: xev.ThreadPool,
    threadpool_shutdown: bool,
    engine: *Engine,
    protected_count: usize,
    running: bool,
    invoke_counter: usize,
    active_tcp_handles: usize, // Track active TCP handles (servers, sockets) that keep process alive
    stdout_buffer: [65536]u8,
    stdout_writer: std.fs.File.Writer,
    unhandled_rejections: std.ArrayList(c.JSValueRef),
    active_servers: std.ArrayList(*tcp.ServerContext), // Track active TCP servers for cleanup

    /// Creates a new Runtime with the given allocator and JavaScript engine.
    /// Creates and owns an event loop configured with a threadpool for async file operations.
    /// The runtime is ready to schedule timers after calling `install_globals()`.
    pub fn init(allocator: Allocator, engine: *Engine) !*Runtime {
        const self = try allocator.create(Runtime);
        errdefer allocator.destroy(self);

        // Initialize threadpool for file operations
        // NOTE: Only epoll and kqueue backends actually use this; io_uring handles
        // file I/O at kernel level. Future optimization: make threadpool optional.
        const threadpool = xev.ThreadPool.init(.{});
        self.threadpool = threadpool;
        self.threadpool_shutdown = false;

        // Initialize event loop with threadpool
        const loop = try xev.Loop.init(.{
            .thread_pool = &self.threadpool,
        });
        self.loop = loop;
        errdefer self.loop.deinit();

        self.allocator = allocator;
        self.engine = engine;
        self.protected_count = 0;
        self.running = false;
        self.invoke_counter = 0;
        self.active_tcp_handles = 0;
        self.stdout_buffer = undefined;
        // Create persistent buffered writer for console.log
        self.stdout_writer = std.fs.File.stdout().writer(&self.stdout_buffer);
        self.unhandled_rejections = std.ArrayList(c.JSValueRef){};
        self.active_servers = std.ArrayList(*tcp.ServerContext){};

        return self;
    }

    /// Cleans up the runtime, freeing resources.
    /// Asserts that all GC-protected values have been properly released.
    /// Note: Timers manage their own cleanup via TimerContext.deinit()
    pub fn deinit(self: *Runtime) void {
        // Flush any remaining console output before cleanup
        _ = self.stdout_writer.interface.flush() catch {};

        // Unprotect any tracked unhandled rejections
        for (self.unhandled_rejections.items) |rejection| {
            c.JSValueUnprotect(self.engine.ctx, rejection);
        }
        self.protected_count -= self.unhandled_rejections.items.len;
        self.unhandled_rejections.deinit(self.allocator);

        // Cleanup any remaining active TCP servers
        // This ensures all GC-protected server contexts are properly freed
        for (self.active_servers.items) |server_ctx| {
            server_ctx.deinit();
            self.allocator.destroy(server_ctx);
        }
        self.active_servers.deinit(self.allocator);

        // Assert no GC leaks
        std.debug.assert(self.protected_count == 0);

        // Shutdown threadpool
        if (!self.threadpool_shutdown) {
            self.threadpool.shutdown();
            self.threadpool_shutdown = true;
        }
        self.threadpool.deinit();

        // Deinit loop (now owned by Runtime)
        self.loop.deinit();

        self.allocator.destroy(self);
    }

    /// Runs the event loop in blocking mode until all operations complete.
    /// Delegates to libxev's loop.run(.until_done) which handles all scheduling.
    /// Returns when no active completions remain, or `stop()` is called.
    /// Reports any unhandled promise rejections to stderr before returning.
    pub fn run(self: *Runtime) void {
        self.running = true;

        // Simple: let libxev manage the loop until all operations are done
        // libxev tracks active completions internally and exits when done
        self.loop.run(.until_done) catch {};

        self.running = false;

        // Flush console output after event loop completes
        _ = self.stdout_writer.interface.flush() catch {};

        // Report any unhandled promise rejections that occurred
        self.report_unhandled_rejections();
    }

    /// Performs a single non-blocking iteration of the event loop.
    /// Processes any ready I/O and timers without blocking.
    /// Returns true if any callbacks were invoked, false otherwise.
    pub fn tick(self: *Runtime) bool {
        const before = self.invoke_counter;

        // Run one non-blocking iteration
        self.loop.run(.no_wait) catch {};

        return self.invoke_counter > before;
    }

    /// Stops the running event loop, causing `run()` to exit.
    /// Sets the running flag to false, which will be checked on next loop iteration.
    pub fn stop(self: *Runtime) void {
        self.running = false;
        self.loop.stop(); // Signal the loop to exit
    }

    /// Register a TCP server with the runtime for lifecycle tracking.
    /// Called when a server is created via Zap.listen().
    pub fn register_server(self: *Runtime, server_ctx: *tcp.ServerContext) !void {
        try self.active_servers.append(self.allocator, server_ctx);
    }

    /// Unregister and cleanup a TCP server.
    /// Called when a server is closed via server.close() or server.stop().
    /// Removes the server from tracking, calls deinit(), and frees the ServerContext.
    pub fn unregister_server(self: *Runtime, server_ctx: *tcp.ServerContext) void {
        // Find and remove from active servers list
        for (self.active_servers.items, 0..) |s, i| {
            if (s == server_ctx) {
                _ = self.active_servers.swapRemove(i);
                break;
            }
        }

        // Cleanup server context (unprotects GC values, closes connections)
        server_ctx.deinit();
        self.allocator.destroy(server_ctx);
    }

    /// Track an unhandled promise rejection.
    /// Called from JavaScript unhandledrejection event handler.
    /// Protects the rejection value from GC so it can be reported later.
    pub fn track_unhandled_rejection(self: *Runtime, rejection: c.JSValueRef) void {
        c.JSValueProtect(self.engine.ctx, rejection);
        self.protected_count += 1;
        self.unhandled_rejections.append(self.allocator, rejection) catch {
            // If append fails, unprotect and continue
            c.JSValueUnprotect(self.engine.ctx, rejection);
            self.protected_count -= 1;
        };
    }

    /// Check if there are any unhandled promise rejections.
    /// Used by main() to determine exit code.
    pub fn has_unhandled_rejections(self: *Runtime) bool {
        return self.unhandled_rejections.items.len > 0;
    }

    /// Report all unhandled promise rejections to stderr.
    /// Called at the end of run() before returning.
    pub fn report_unhandled_rejections(self: *Runtime) void {
        if (self.unhandled_rejections.items.len == 0) return;

        // Report each unhandled rejection
        for (self.unhandled_rejections.items) |rejection| {
            const info = self.engine.extract_exception(self.allocator, rejection);

            var buf: [4096]u8 = undefined;
            var bw = std.fs.File.stderr().writer(&buf);

            _ = bw.interface.writeAll("\nerror: Unhandled promise rejection\n") catch {};
            _ = self.engine.write_formatted_error(&bw.interface, self.allocator, info) catch {};
            _ = bw.interface.flush() catch {};
        }
    }

    /// Submit a timer operation to the event loop.
    /// This is the centralized method for scheduling all timer operations.
    /// Provides visibility and instrumentation for timer submissions.
    pub fn submit_timer(self: *Runtime, ctx: *TimerContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("submit_timer: delay={d}ms, interval={?d}ms", .{ ctx.delay_ms, ctx.interval_ms });
        }

        ctx.timer.run(
            &self.loop,
            &ctx.completion,
            ctx.delay_ms,
            TimerContext,
            ctx,
            timers.timer_context_callback,
        );
    }

    /// Cancel a timer operation.
    /// This is the centralized method for canceling all timer operations.
    pub fn cancel_timer_operation(self: *Runtime, ctx: *TimerContext, cancel_ctx: *TimerCancelContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("cancel_timer: canceling timer", .{});
        }

        cancel_ctx.timer_ctx = ctx;
        ctx.timer.cancel(
            &self.loop,
            &ctx.completion,
            &cancel_ctx.completion,
            timers.TimerCancelContext,
            cancel_ctx,
            timers.timer_cancel_callback,
        );
    }

    /// Submit a file read operation to the event loop.
    /// This is the centralized method for all file read operations.
    pub fn submit_file_read(self: *Runtime, ctx: *file.FileReadContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("submit_file_read: path={s}", .{ctx.path});
        }

        ctx.xev_file.read(
            &self.loop,
            &ctx.completion,
            .{ .slice = ctx.buffer },
            file.FileReadContext,
            ctx,
            file.file_read_complete,
        );
    }

    /// Submit a FileSink write operation to the event loop.
    /// This is the centralized method for all FileSink write operations.
    pub fn submit_file_sink_write(self: *Runtime, ctx: *file.FileSinkWriteContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("submit_file_sink_write: bytes={d}", .{ctx.data_buffer.len});
        }

        ctx.xev_file.write(
            &self.loop,
            &ctx.completion,
            .{ .slice = ctx.data_buffer },
            file.FileSinkWriteContext,
            ctx,
            file.file_sink_write_complete,
        );
    }

    /// Invoke a JavaScript callback with arguments.
    /// Handles exception reporting and tracks invocation count.
    pub fn invoke_js_callback(self: *Runtime, callback: c.JSObjectRef, args: []c.JSValueRef) void {
        const ctx = self.engine.ctx;
        const global = c.JSContextGetGlobalObject(ctx);

        var exception: c.JSValueRef = null;
        const result = c.JSObjectCallAsFunction(
            ctx,
            callback,
            global,
            args.len,
            args.ptr,
            &exception,
        );
        _ = result;

        if (exception != null) {
            self.engine.report_exception(self.allocator, exception);
        }

        self.invoke_counter += 1;
    }

    // Helper to extract runtime from private data
    pub fn get_from_context(ctx: c.JSContextRef) ?*Runtime {
        const global = c.JSContextGetGlobalObject(ctx);
        const prop_name = c.JSStringCreateWithUTF8CString("__zapRuntime__");
        defer c.JSStringRelease(prop_name);

        var ex: c.JSValueRef = null;
        const value = c.JSObjectGetProperty(ctx, global, prop_name, &ex);
        if (ex != null or value == null) return null;
        if (!c.JSValueIsObject(ctx, value)) return null;

        const obj = c.JSValueToObject(ctx, value, &ex);
        if (ex != null or obj == null) return null;

        const private_data = c.JSObjectGetPrivate(obj);
        if (private_data == null) return null;

        return @ptrCast(@alignCast(private_data));
    }

    // Handler for unhandled promise rejections
    fn unhandled_rejection_callback(
        ctx: c.JSContextRef,
        _: c.JSObjectRef,
        _: c.JSObjectRef,
        argc: usize,
        argv: [*c]const c.JSValueRef,
        _: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        const runtime = get_from_context(ctx) orelse {
            return c.JSValueMakeUndefined(ctx);
        };

        // Expect: handler(event) where event has .reason property
        if (argc > 0 and argv[0] != null) {
            // Try to extract event.reason
            var ex: c.JSValueRef = null;
            if (c.JSValueIsObject(ctx, argv[0])) {
                const event_obj = c.JSValueToObject(ctx, argv[0], &ex);
                if (ex == null and event_obj != null) {
                    const prop_name = c.JSStringCreateWithUTF8CString("reason");
                    defer c.JSStringRelease(prop_name);

                    const reason = c.JSObjectGetProperty(ctx, event_obj, prop_name, &ex);
                    if (ex == null and reason != null) {
                        runtime.track_unhandled_rejection(reason);
                        return c.JSValueMakeUndefined(ctx);
                    }
                }
            }

            // Fallback: if not an event object, treat first arg as the rejection reason
            runtime.track_unhandled_rejection(argv[0]);
        }

        return c.JSValueMakeUndefined(ctx);
    }

    // console.log(...args)
    fn console_log_callback(
        ctx: c.JSContextRef,
        _: c.JSObjectRef,
        _: c.JSObjectRef,
        argc: usize,
        argv: [*c]const c.JSValueRef,
        _: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        const runtime = get_from_context(ctx) orelse {
            return c.JSValueMakeUndefined(ctx);
        };

        // Write directly to buffered stdout (no intermediate buffer)
        const w = &runtime.stdout_writer.interface;
        var first = true;
        var i: usize = 0;
        while (i < argc) : (i += 1) {
            if (!first) _ = w.writeAll(" ") catch {};
            first = false;
            if (argv[i] != null) {
                runtime.engine.write_value(w, argv[i]);
            }
        }
        _ = w.writeByte('\n') catch {};

        return c.JSValueMakeUndefined(ctx);
    }

    /// Installs console.log on the global object.
    pub fn install_console(self: *Runtime) !void {
        const console_obj = self.engine.create_object();
        const log_fn = self.engine.create_function("log", console_log_callback);
        try self.engine.set_property(console_obj, "log", log_fn, c.kJSPropertyAttributeReadOnly);
        try self.engine.set_global_object("console", console_obj);
    }

    /// Installs unhandled promise rejection tracking.
    /// Uses a JavaScript polyfill to hook into promise rejections since JSC doesn't
    /// provide direct C API for this. The polyfill tracks rejections and calls our
    /// native handler when promises are rejected without a .catch() handler.
    fn install_rejection_tracking(self: *Runtime) !void {
        // Create native handler function
        const handler_fn = self.engine.create_function("__zapTrackRejection__", unhandled_rejection_callback);
        try self.engine.set_global_object("__zapTrackRejection__", handler_fn);

        // Install JavaScript polyfill to track unhandled rejections
        // Uses a simplified approach: mark all rejections as potentially unhandled,
        // then check after one microtask if they still don't have handlers
        const polyfill =
            \\(() => {
            \\  const rejections = new Map();
            \\  const originalThen = Promise.prototype.then;
            \\  const originalCatch = Promise.prototype.catch;
            \\
            \\  // Patch then() to mark promise as handled if rejection handler provided
            \\  Promise.prototype.then = function(onFulfilled, onRejected) {
            \\    if (onRejected) {
            \\      rejections.delete(this);
            \\    }
            \\    const result = originalThen.call(this, onFulfilled, onRejected);
            \\    // Track the returned promise too
            \\    trackPromise(result);
            \\    return result;
            \\  };
            \\
            \\  // Patch catch() to mark promise as handled
            \\  Promise.prototype.catch = function(onRejected) {
            \\    rejections.delete(this);
            \\    const result = originalCatch.call(this, onRejected);
            \\    // Track the returned promise too
            \\    trackPromise(result);
            \\    return result;
            \\  };
            \\
            \\  // Helper to track a promise for unhandled rejection
            \\  function trackPromise(promise) {
            \\    if (!promise || typeof promise.then !== 'function') return;
            \\
            \\    // Mark as potentially unhandled
            \\    rejections.set(promise, null);
            \\
            \\    // Attach hidden handler to catch the actual rejection
            \\    // Use original method to avoid infinite recursion
            \\    originalThen.call(promise, null, (reason) => {
            \\      if (rejections.has(promise)) {
            \\        rejections.delete(promise);
            \\        __zapTrackRejection__({ reason: reason });
            \\      }
            \\    });
            \\  }
            \\
            \\  // Wrap Promise constructor
            \\  const OriginalPromise = Promise;
            \\  globalThis.Promise = function(executor) {
            \\    const promise = new OriginalPromise(executor);
            \\    trackPromise(promise);
            \\    return promise;
            \\  };
            \\
            \\  // Copy static methods and prototype
            \\  Object.setPrototypeOf(globalThis.Promise, OriginalPromise);
            \\  globalThis.Promise.prototype = OriginalPromise.prototype;
            \\  Object.getOwnPropertyNames(OriginalPromise).forEach(name => {
            \\    if (name !== 'prototype' && name !== 'length' && name !== 'name') {
            \\      globalThis.Promise[name] = OriginalPromise[name];
            \\    }
            \\  });
            \\})();
        ;
        _ = self.engine.eval_script(self.allocator, polyfill, "<rejection-tracking>") catch |err| {
            std.debug.print("Warning: Failed to install rejection tracking: {}\n", .{err});
            return;
        };
    }

    /// Installs the Zap global object with runtime metadata and file I/O APIs.
    fn install_zap_global(self: *Runtime) !void {
        const ctx = self.engine.ctx;

        // Create Zap object
        const zap_obj = self.engine.create_object();

        // Add Zap.version property
        const version = c.JSStringCreateWithUTF8CString(Version);
        defer c.JSStringRelease(version);
        const version_value = c.JSValueMakeString(ctx, version);
        try self.engine.set_property(zap_obj, "version", version_value, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

        // Add Zap.engine property
        const engine_name = c.JSStringCreateWithUTF8CString(Engine_Name);
        defer c.JSStringRelease(engine_name);
        const engine_value = c.JSValueMakeString(ctx, engine_name);
        try self.engine.set_property(zap_obj, "engine", engine_value, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

        // Install file I/O methods
        try file.install_file_io(self.engine, zap_obj);

        // Install TCP methods
        try tcp.install_tcp(self.engine, zap_obj);

        // Set as global
        try self.engine.set_global_object("Zap", zap_obj);
    }

    /// Installs all global JavaScript APIs (console, timers) on the global object.
    /// Must be called before executing JavaScript code that uses these APIs.
    pub fn install_globals(self: *Runtime) !void {
        const ctx = self.engine.ctx;
        const global = c.JSContextGetGlobalObject(ctx);

        // Create wrapper object to store runtime pointer (needed by timer and other APIs)
        const wrapper_class = c.JSClassCreate(&std.mem.zeroes(c.JSClassDefinition));
        defer c.JSClassRelease(wrapper_class);

        const wrapper = c.JSObjectMake(ctx, wrapper_class, self);
        const prop_name = c.JSStringCreateWithUTF8CString("__zapRuntime__");
        defer c.JSStringRelease(prop_name);

        c.JSObjectSetProperty(ctx, global, prop_name, wrapper, c.kJSPropertyAttributeDontEnum, null);

        // Install APIs
        try self.install_console();
        try timers.install_timers(self);
        try self.install_zap_global();
        try self.install_rejection_tracking();
    }
};
