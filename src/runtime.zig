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
const fs = @import("sys/file.zig");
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
    console_buffer: []u8,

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

        // Allocate reusable buffer for console.log string conversions
        // 16KB should handle most log messages without syscalls
        const console_buffer = try allocator.alloc(u8, 16384);
        errdefer allocator.free(console_buffer);

        self.allocator = allocator;
        self.engine = engine;
        self.protected_count = 0;
        self.running = false;
        self.invoke_counter = 0;
        self.console_buffer = console_buffer;

        return self;
    }

    /// Cleans up the runtime, freeing resources.
    /// Asserts that all GC-protected values have been properly released.
    /// Note: Timers manage their own cleanup via TimerContext.deinit()
    pub fn deinit(self: *Runtime) void {
        // Assert no GC leaks
        std.debug.assert(self.protected_count == 0);

        // Free console buffer
        self.allocator.free(self.console_buffer);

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
    pub fn run(self: *Runtime) void {
        self.running = true;

        // Simple: let libxev manage the loop until all operations are done
        // libxev tracks active completions internally and exits when done
        self.loop.run(.until_done) catch {};

        self.running = false;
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
    pub fn submit_file_read(self: *Runtime, ctx: *fs.FileReadContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("submit_file_read: path={s}", .{ctx.path});
        }

        ctx.xev_file.read(
            &self.loop,
            &ctx.completion,
            .{ .slice = ctx.buffer },
            fs.FileReadContext,
            ctx,
            fs.file_read_complete,
        );
    }

    /// Submit a file write operation to the event loop.
    /// This is the centralized method for all file write operations.
    pub fn submit_file_write(self: *Runtime, ctx: *fs.FileWriteContext) void {
        const builtin = @import("builtin");
        if (comptime builtin.mode == .Debug) {
            std.log.debug("submit_file_write: path={s}, bytes={d}", .{ ctx.dest_path, ctx.data_buffer.len });
        }

        ctx.xev_file.write(
            &self.loop,
            &ctx.completion,
            .{ .slice = ctx.data_buffer },
            fs.FileWriteContext,
            ctx,
            fs.file_write_complete,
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
    pub fn get_runtime_from_context(ctx: c.JSContextRef) ?*Runtime {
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

    // console.log(...args)
    fn console_log_callback(
        ctx: c.JSContextRef,
        _: c.JSObjectRef,
        _: c.JSObjectRef,
        argc: usize,
        argv: [*c]const c.JSValueRef,
        _: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        const runtime = get_runtime_from_context(ctx) orelse {
            return c.JSValueMakeUndefined(ctx);
        };

        // Use reusable buffer pool to avoid mmap/munmap syscalls
        var fba = std.heap.FixedBufferAllocator.init(runtime.console_buffer);

        // Build output in stack buffer, then single write to avoid repeated stdout locks
        var buf: [4096]u8 = undefined;
        var fbs = std.io.fixedBufferStream(&buf);
        const w = fbs.writer();
        var first = true;
        var i: usize = 0;
        while (i < argc) : (i += 1) {
            if (!first) _ = w.writeAll(" ") catch {};
            first = false;
            if (argv[i] != null) {
                Engine.write_value(ctx, w, fba.allocator(), argv[i]);
            }
        }
        _ = w.writeByte('\n') catch {};

        // Single unbuffered write to stdout
        _ = std.fs.File.stdout().writeAll(fbs.getWritten()) catch {};
        return c.JSValueMakeUndefined(ctx);
    }

    /// Installs console.log on the global object.
    pub fn install_console(self: *Runtime) !void {
        const console_obj = self.engine.create_object();
        const log_fn = self.engine.create_function("log", console_log_callback);
        try self.engine.set_property(console_obj, "log", log_fn, c.kJSPropertyAttributeReadOnly);
        try self.engine.set_global_object("console", console_obj);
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
        try fs.install_file_io(self.engine, zap_obj);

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
    }
};
