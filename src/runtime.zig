//! Runtime integration of timer scheduler with libxev event loop.
//!
//! This module provides a single-driver timer system that integrates the
//! Scheduler with libxev's event loop. It uses one xev.Timer that gets
//! re-armed to fire at the earliest due timer time.
//!
//! Key features:
//! - Single reusable xev.Timer driver
//! - Automatic re-arming when new earlier timers are scheduled
//! - Blocking run() and non-blocking tick() APIs
//! - Proper cancellation and cleanup

const std = @import("std");
const Allocator = std.mem.Allocator;
const xev = @import("xev");
const Scheduler = @import("scheduler.zig").Scheduler;
const Engine = @import("engine.zig").Engine;
const bindings = @import("bindings.zig");
const c = bindings.c;
const zap = @import("sys/zap.zig");

/// Runtime metadata
pub const Name = "Zap";
pub const Version = "0.1.0";
pub const Engine_Name = "JavaScriptCore";

const JsTimerBinding = struct {
    cb: c.JSObjectRef,
    args: []c.JSValueRef,
    interval_ms: u32,
    in_invoke: bool = false,
    canceled: bool = false,
};

/// JavaScript runtime with timer support via libxev event loop.
/// Integrates Scheduler, Engine (JavaScriptCore), and libxev for async timer execution.
/// Manages GC protection for JavaScript callbacks and arguments.
/// Owns and manages the event loop and threadpool for file operations.
pub const Runtime = struct {
    allocator: Allocator,
    loop: xev.Loop,
    threadpool: xev.ThreadPool,
    threadpool_shutdown: bool,
    scheduler: *Scheduler,
    engine: *Engine,
    bindings: std.AutoHashMap(u64, *JsTimerBinding),
    protected_count: usize,
    pending_operations: usize,
    driver: xev.Timer,
    driver_completion: xev.Completion,
    driver_armed: bool,
    driver_due_ns: u64,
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
        const threadpool = xev.ThreadPool.init(.{});
        self.threadpool = threadpool;
        self.threadpool_shutdown = false;

        // Initialize event loop with threadpool
        const loop = try xev.Loop.init(.{ .thread_pool = &self.threadpool });
        self.loop = loop;
        errdefer self.loop.deinit();

        const scheduler_mod = @import("scheduler.zig");
        const now_ctx = scheduler_mod.NowContext{
            .ptr = self,
            .nowFn = now_fn_impl,
        };

        const scheduler = try Scheduler.init(allocator, now_ctx);
        errdefer scheduler.deinit();

        // Allocate reusable buffer for console.log string conversions
        // 16KB should handle most log messages without syscalls
        const console_buffer = try allocator.alloc(u8, 16384);
        errdefer allocator.free(console_buffer);

        self.allocator = allocator;
        self.scheduler = scheduler;
        self.engine = engine;
        self.bindings = std.AutoHashMap(u64, *JsTimerBinding).init(allocator);
        self.protected_count = 0;
        self.pending_operations = 0;
        self.driver = try xev.Timer.init();
        self.driver_completion = .{};
        self.driver_armed = false;
        self.driver_due_ns = 0;
        self.running = false;
        self.invoke_counter = 0;
        self.console_buffer = console_buffer;

        return self;
    }

    /// Cleans up the runtime, canceling all timers and freeing resources.
    /// Asserts that all GC-protected values have been properly released.
    pub fn deinit(self: *Runtime) void {
        // Cancel driver if armed
        if (self.driver_armed) {
            self.cancel_driver();
        }

        // Clean up all remaining bindings
        var it = self.bindings.iterator();
        while (it.next()) |entry| {
            self.cleanup_binding(entry.value_ptr.*);
        }
        self.bindings.deinit();

        // Assert no GC leaks
        std.debug.assert(self.protected_count == 0);

        // Free console buffer
        self.allocator.free(self.console_buffer);

        self.scheduler.deinit();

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

    /// Register a new pending async operation (file I/O, network, etc.)
    pub fn add_pending_operation(self: *Runtime) void {
        self.pending_operations += 1;
    }

    /// Mark an async operation as complete
    pub fn complete_pending_operation(self: *Runtime) void {
        std.debug.assert(self.pending_operations > 0); // catch double-completion bugs
        self.pending_operations -= 1;
    }

    fn schedule_js_timer(
        self: *Runtime,
        cb: c.JSObjectRef,
        args: []c.JSValueRef,
        delay_ms: u64,
        interval_ms: u32,
    ) !u64 {
        const ctx = self.engine.ctx;

        // Protect callback
        c.JSValueProtect(ctx, cb);
        self.protected_count += 1;
        errdefer {
            c.JSValueUnprotect(ctx, cb);
            self.protected_count -= 1;
        }

        // Protect args
        for (args) |arg| {
            c.JSValueProtect(ctx, arg);
            self.protected_count += 1;
        }
        errdefer {
            for (args) |arg| {
                c.JSValueUnprotect(ctx, arg);
                self.protected_count -= 1;
            }
        }

        // Schedule with scheduler
        const id = try self.scheduler.schedule(delay_ms, interval_ms);
        errdefer _ = self.scheduler.cancel(id);

        // Create binding
        const binding = try self.allocator.create(JsTimerBinding);
        errdefer self.allocator.destroy(binding);

        binding.* = .{
            .cb = cb,
            .args = args,
            .interval_ms = interval_ms,
        };

        try self.bindings.put(id, binding);

        // Re-arm driver if needed
        if (self.driver_armed) {
            const maybe_top = self.scheduler.heap.peek();
            if (maybe_top) |top| {
                if (top.due_ns < self.driver_due_ns) {
                    _ = self.arm_driver();
                }
            }
        } else {
            _ = self.arm_driver();
        }

        return id;
    }

    fn cancel_timer(self: *Runtime, id: u64) void {
        _ = self.scheduler.cancel(id);

        if (self.bindings.get(id)) |binding| {
            if (binding.in_invoke) {
                // Defer cleanup if currently invoking
                binding.canceled = true;
            } else {
                // Clean up immediately
                _ = self.bindings.remove(id);
                self.cleanup_binding(binding);
            }
        }

        // Cancel driver if no more timers remain to unblock run()
        if (self.scheduler.count() == 0) {
            self.cancel_driver();
        }
    }

    /// Runs the event loop in blocking mode until all timers and pending operations complete.
    /// Fires due timers, arms the driver, and blocks on libxev until the next timer.
    /// Returns when no timers or pending operations remain, or `stop()` is called.
    pub fn run(self: *Runtime) void {
        self.running = true;

        while (self.running) {
            // Drain already-due timers
            self.fire_due(self.get_now_ns()) catch {};

            // Exit if no more timers AND no pending operations
            if (self.scheduler.count() == 0 and self.pending_operations == 0) break;

            // If we have pending operations but no timers, run loop once for I/O
            if (self.scheduler.count() == 0) {
                self.loop.run(.once) catch {};
                continue;
            }

            // Arm for next timer
            const maybe_delay = self.arm_driver();
            if (maybe_delay == null or !self.driver_armed) break;

            const delay = maybe_delay.?;
            if (delay == 0) {
                // Top is due now; don't block waiting on xev — loop to drain immediately
                continue;
            }

            // Block for one completion
            self.loop.run(.once) catch {};

            // Drain again and exit if both timers and operations are done
            self.fire_due(self.get_now_ns()) catch {};
            if (self.scheduler.count() == 0 and self.pending_operations == 0) break;
        }

        self.running = false;
    }

    /// Performs a single non-blocking iteration of the event loop.
    /// Fires any due timers and processes pending I/O without blocking.
    /// Returns true if any timer callbacks were invoked, false otherwise.
    pub fn tick(self: *Runtime) bool {
        const before = self.invoke_counter;

        // Fire any timers that are already due
        const now_ns = self.get_now_ns();
        self.fire_due(now_ns) catch {};

        // Re-arm driver for next timer
        self.arm_driver();

        // Run one non-blocking iteration
        self.loop.run(.no_wait) catch {};

        return self.invoke_counter > before;
    }

    /// Stops the running event loop, causing `run()` to exit.
    /// Cancels the driver timer to unblock the event loop.
    pub fn stop(self: *Runtime) void {
        self.running = false;
        self.cancel_driver();
    }

    fn ns_to_ms_ceil(ns: u64) u64 {
        return (ns + 999_999) / 1_000_000;
    }

    fn cancel_driver(self: *Runtime) void {
        // Simply mark as disarmed - the callback will handle cleanup if it fires
        self.driver_armed = false;
    }

    fn arm_driver(self: *Runtime) ?u64 {
        const maybe_top = self.scheduler.heap.peek();

        // No timers left - cancel if armed
        if (maybe_top == null) {
            if (self.driver_armed) {
                self.cancel_driver();
            }
            return null;
        }

        const top = maybe_top.?;
        const now_ns = self.get_now_ns();
        const delay_ns: u64 = if (top.due_ns > now_ns) top.due_ns - now_ns else 0;

        // If already armed, keep it (even if new timer is earlier - the callback will re-arm)
        if (self.driver_armed) {
            return delay_ns;
        }

        // Don't arm for zero delay - let run() loop drain immediately
        if (delay_ns == 0) return 0;

        // Reset completion and convert to milliseconds
        self.driver_completion = .{};
        const delay_ms = ns_to_ms_ceil(delay_ns);
        self.driver.run(
            &self.loop,
            &self.driver_completion,
            delay_ms,
            Runtime,
            self,
            driver_callback,
        );
        self.driver_due_ns = top.due_ns;
        self.driver_armed = true;
        return delay_ns;
    }

    fn driver_callback(
        userdata: ?*Runtime,
        loop: *xev.Loop,
        comp: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = loop;
        _ = comp;
        result catch {};

        const self = userdata.?;

        // Mark driver as disarmed (completion has fired)
        // Let run() or tick() handle draining and re-arming
        self.driver_armed = false;

        return .disarm;
    }

    fn fire_due(self: *Runtime, now_ns: u64) !void {
        var due = try self.scheduler.pop_due(now_ns);
        defer due.deinit(self.scheduler.allocator);

        for (due.items) |timer| {
            if (timer.canceled) {
                self.scheduler.allocator.destroy(timer);
                continue;
            }

            // Find binding
            const maybe_binding = self.bindings.get(timer.id);
            if (maybe_binding == null) {
                // Already cleaned up
                self.scheduler.allocator.destroy(timer);
                continue;
            }

            const binding = maybe_binding.?;

            // Mark as invoking and invoke callback
            binding.in_invoke = true;
            self.invoke_callback(binding);
            binding.in_invoke = false;
            self.invoke_counter += 1;

            // Handle one-shot vs interval
            if (binding.interval_ms == 0) {
                // One-shot: clean up
                _ = self.bindings.remove(timer.id);
                self.cleanup_binding(binding);
                self.scheduler.allocator.destroy(timer);
            } else {
                // Interval: check if canceled during invoke
                if (binding.canceled) {
                    _ = self.bindings.remove(timer.id);
                    self.cleanup_binding(binding);
                    self.scheduler.allocator.destroy(timer);
                } else {
                    try self.scheduler.reschedule(timer, now_ns);
                }
            }
        }
    }

    fn invoke_callback(self: *Runtime, binding: *JsTimerBinding) void {
        const ctx = self.engine.ctx;
        const global = c.JSContextGetGlobalObject(ctx);

        var exception: c.JSValueRef = null;
        const result = c.JSObjectCallAsFunction(
            ctx,
            binding.cb,
            global,
            binding.args.len,
            binding.args.ptr,
            &exception,
        );
        _ = result;

        if (exception != null) {
            self.engine.report_exception(self.allocator, exception);
        }
    }

    fn cleanup_binding(self: *Runtime, binding: *JsTimerBinding) void {
        const ctx = self.engine.ctx;

        // Unprotect callback
        c.JSValueUnprotect(ctx, binding.cb);
        self.protected_count -= 1;

        // Unprotect args
        for (binding.args) |arg| {
            c.JSValueUnprotect(ctx, arg);
            self.protected_count -= 1;
        }

        // Free args array
        self.allocator.free(binding.args);

        // Destroy binding
        self.allocator.destroy(binding);
    }

    fn get_now_ns(self: *Runtime) u64 {
        _ = self;
        return @intCast(std.time.nanoTimestamp());
    }

    fn now_fn_impl(ptr: *anyopaque) u64 {
        const self: *Runtime = @ptrCast(@alignCast(ptr));
        return self.get_now_ns();
    }

    // Helper to extract runtime from private data
    fn get_runtime_from_context(ctx: c.JSContextRef) ?*Runtime {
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

    // Helper to convert JSValue to u64
    fn js_value_to_u64(ctx: c.JSContextRef, value: c.JSValueRef) ?u64 {
        if (!c.JSValueIsNumber(ctx, value)) return null;

        var ex: c.JSValueRef = null;
        const n = c.JSValueToNumber(ctx, value, &ex);
        if (ex != null or n < 0) return null;

        return @intFromFloat(n);
    }

    // Helper to set exception
    fn set_exception(ctx: c.JSContextRef, exception: [*c]c.JSValueRef, message: [:0]const u8) void {
        const msg_str = c.JSStringCreateWithUTF8CString(message);
        defer c.JSStringRelease(msg_str);
        exception.* = c.JSValueMakeString(ctx, msg_str);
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

    // setTimeout(callback, delay, ...args)
    fn set_timeout_callback(
        ctx: c.JSContextRef,
        function: c.JSObjectRef,
        thisObject: c.JSObjectRef,
        argument_count: usize,
        arguments: [*c]const c.JSValueRef,
        exception: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        _ = function;
        _ = thisObject;

        const runtime = get_runtime_from_context(ctx) orelse {
            set_exception(ctx, exception, "Runtime not found");
            return c.JSValueMakeUndefined(ctx);
        };

        // Validate arguments
        if (argument_count < 1) {
            set_exception(ctx, exception, "setTimeout requires at least 1 argument");
            return c.JSValueMakeUndefined(ctx);
        }

        // Validate callback is function
        const cb = arguments[0];
        if (!c.JSValueIsObject(ctx, cb)) {
            set_exception(ctx, exception, "Callback must be a function");
            return c.JSValueMakeUndefined(ctx);
        }

        var ex: c.JSValueRef = null;
        const cb_obj = c.JSValueToObject(ctx, cb, &ex);
        if (ex != null or cb_obj == null or !c.JSObjectIsFunction(ctx, cb_obj)) {
            set_exception(ctx, exception, "Callback must be a function");
            return c.JSValueMakeUndefined(ctx);
        }

        // Coerce delay to u64 (default 0)
        const delay_ms: u64 = if (argument_count >= 2)
            js_value_to_u64(ctx, arguments[1]) orelse 0
        else
            0;

        // Capture variadic args (skip callback and delay)
        const args_start: usize = 2;
        const args_count = if (argument_count > args_start)
            argument_count - args_start
        else
            0;

        const args = runtime.allocator.alloc(c.JSValueRef, args_count) catch {
            set_exception(ctx, exception, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };

        var i: usize = 0;
        while (i < args_count) : (i += 1) {
            args[i] = arguments[args_start + i];
        }

        // Schedule timer
        const timer_id = runtime.schedule_js_timer(cb_obj, args, delay_ms, 0) catch {
            runtime.allocator.free(args);
            set_exception(ctx, exception, "Failed to schedule timer");
            return c.JSValueMakeUndefined(ctx);
        };

        // Return timer ID as number
        return c.JSValueMakeNumber(ctx, @floatFromInt(timer_id));
    }

    // clearTimeout(id)
    fn clear_timeout_callback(
        ctx: c.JSContextRef,
        function: c.JSObjectRef,
        thisObject: c.JSObjectRef,
        argumentCount: usize,
        arguments: [*c]const c.JSValueRef,
        exception: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        _ = function;
        _ = thisObject;
        _ = exception;

        const runtime = get_runtime_from_context(ctx) orelse {
            return c.JSValueMakeUndefined(ctx);
        };

        if (argumentCount < 1) {
            return c.JSValueMakeUndefined(ctx);
        }

        const timer_id = js_value_to_u64(ctx, arguments[0]) orelse {
            return c.JSValueMakeUndefined(ctx);
        };

        runtime.cancel_timer(timer_id);

        return c.JSValueMakeUndefined(ctx);
    }

    // setInterval(callback, interval, ...args)
    fn set_interval_callback(
        ctx: c.JSContextRef,
        function: c.JSObjectRef,
        thisObject: c.JSObjectRef,
        argumentCount: usize,
        arguments: [*c]const c.JSValueRef,
        exception: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        _ = function;
        _ = thisObject;

        const runtime = get_runtime_from_context(ctx) orelse {
            set_exception(ctx, exception, "Runtime not found");
            return c.JSValueMakeUndefined(ctx);
        };

        // Validate arguments
        if (argumentCount < 1) {
            set_exception(ctx, exception, "setInterval requires at least 1 argument");
            return c.JSValueMakeUndefined(ctx);
        }

        // Validate callback is function
        const cb = arguments[0];
        if (!c.JSValueIsObject(ctx, cb)) {
            set_exception(ctx, exception, "Callback must be a function");
            return c.JSValueMakeUndefined(ctx);
        }

        var ex: c.JSValueRef = null;
        const cb_obj = c.JSValueToObject(ctx, cb, &ex);
        if (ex != null or cb_obj == null or !c.JSObjectIsFunction(ctx, cb_obj)) {
            set_exception(ctx, exception, "Callback must be a function");
            return c.JSValueMakeUndefined(ctx);
        }

        // Coerce interval to u64 (default 0, but should be > 0 for intervals)
        const interval_ms_u64: u64 = if (argumentCount >= 2)
            js_value_to_u64(ctx, arguments[1]) orelse 0
        else
            0;

        const interval_ms: u32 = @intCast(@min(interval_ms_u64, std.math.maxInt(u32)));

        // Capture variadic args (skip callback and interval)
        const args_start: usize = 2;
        const args_count = if (argumentCount > args_start)
            argumentCount - args_start
        else
            0;

        const args = runtime.allocator.alloc(c.JSValueRef, args_count) catch {
            set_exception(ctx, exception, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };

        var i: usize = 0;
        while (i < args_count) : (i += 1) {
            args[i] = arguments[args_start + i];
        }

        // Schedule timer (interval_ms used for both delay and interval)
        const timer_id = runtime.schedule_js_timer(cb_obj, args, interval_ms_u64, interval_ms) catch {
            runtime.allocator.free(args);
            set_exception(ctx, exception, "Failed to schedule timer");
            return c.JSValueMakeUndefined(ctx);
        };

        // Return timer ID as number
        return c.JSValueMakeNumber(ctx, @floatFromInt(timer_id));
    }

    // clearInterval(id) - same as clearTimeout
    fn clear_interval_callback(
        ctx: c.JSContextRef,
        function: c.JSObjectRef,
        thisObject: c.JSObjectRef,
        argumentCount: usize,
        arguments: [*c]const c.JSValueRef,
        exception: [*c]c.JSValueRef,
    ) callconv(.c) c.JSValueRef {
        return clear_timeout_callback(ctx, function, thisObject, argumentCount, arguments, exception);
    }

    /// Installs console.log on the global object.
    pub fn install_console(self: *Runtime) !void {
        const console_obj = self.engine.create_object();
        const log_fn = self.engine.create_function("log", console_log_callback);
        try self.engine.set_property(console_obj, "log", log_fn, c.kJSPropertyAttributeReadOnly);
        try self.engine.set_global_object("console", console_obj);
    }

    /// Installs JavaScript timer APIs (setTimeout, clearTimeout, setInterval, clearInterval)
    /// on the global object.
    fn install_timers(self: *Runtime) !void {
        const ctx = self.engine.ctx;
        const global = c.JSContextGetGlobalObject(ctx);

        // Create wrapper object to store runtime pointer (still needs raw JSC for private data)
        const wrapper_class = c.JSClassCreate(&std.mem.zeroes(c.JSClassDefinition));
        defer c.JSClassRelease(wrapper_class);

        const wrapper = c.JSObjectMake(ctx, wrapper_class, self);
        const prop_name = c.JSStringCreateWithUTF8CString("__zapRuntime__");
        defer c.JSStringRelease(prop_name);

        c.JSObjectSetProperty(ctx, global, prop_name, wrapper, c.kJSPropertyAttributeDontEnum, null);

        // Register timer functions using Engine API
        const set_timeout_fn = self.engine.create_function("setTimeout", set_timeout_callback);
        try self.engine.set_global_object("setTimeout", set_timeout_fn);

        const clear_timeout_fn = self.engine.create_function("clearTimeout", clear_timeout_callback);
        try self.engine.set_global_object("clearTimeout", clear_timeout_fn);

        const set_interval_fn = self.engine.create_function("setInterval", set_interval_callback);
        try self.engine.set_global_object("setInterval", set_interval_fn);

        const clear_interval_fn = self.engine.create_function("clearInterval", clear_interval_callback);
        try self.engine.set_global_object("clearInterval", clear_interval_fn);
    }

    /// Installs all global JavaScript APIs (console, timers) on the global object.
    /// Must be called before executing JavaScript code that uses these APIs.
    pub fn install_globals(self: *Runtime) !void {
        try self.install_console();
        try self.install_timers();
        try zap.install_zap_global(self.engine);
    }
};

// Integration tests for JavaScript timer bindings
test "setTimeout fires callback once" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let fired = false;
        \\setTimeout(() => { fired = true; }, 10);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");

    // Run the event loop
    runtime.run();

    // Check that callback fired
    const check_script = "fired";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;
    try testing.expect(c.JSValueIsBoolean(ctx, result));
    try testing.expect(c.JSValueToBoolean(ctx, result));

    // Verify GC safety
    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "setTimeout passes arguments to callback" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let result = null;
        \\setTimeout((a, b, c) => { result = a + b + c; }, 10, 1, 2, 3);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    const check_script = "result";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;

    var ex: c.JSValueRef = null;
    const n = c.JSValueToNumber(ctx, result, &ex);
    try testing.expect(ex == null);
    try testing.expectEqual(@as(f64, 6.0), n);

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "clearTimeout cancels timer" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let fired = false;
        \\const id = setTimeout(() => { fired = true; }, 10);
        \\clearTimeout(id);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    const check_script = "fired";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;
    try testing.expect(c.JSValueIsBoolean(ctx, result));
    try testing.expect(!c.JSValueToBoolean(ctx, result));

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "setInterval fires repeatedly" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let count = 0;
        \\let id = null;
        \\id = setInterval(() => {
        \\    count++;
        \\    if (count >= 3) clearInterval(id);
        \\}, 10);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    const check_script = "count";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;

    var ex: c.JSValueRef = null;
    const n = c.JSValueToNumber(ctx, result, &ex);
    try testing.expect(ex == null);
    try testing.expectEqual(@as(f64, 3.0), n);

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "clearInterval stops repeating timer" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let count = 0;
        \\const id = setInterval(() => { count++; }, 10);
        \\setTimeout(() => { clearInterval(id); }, 35);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    const check_script = "count";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;

    var ex: c.JSValueRef = null;
    const n = c.JSValueToNumber(ctx, result, &ex);
    try testing.expect(ex == null);
    // Should fire around 3-4 times before being cleared
    try testing.expect(n >= 2.0 and n <= 4.0);

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "exception in callback doesn't crash runtime" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let firstFired = false;
        \\let secondFired = false;
        \\setTimeout(() => {
        \\    firstFired = true;
        \\    throw new Error("Test error");
        \\}, 10);
        \\setTimeout(() => { secondFired = true; }, 20);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    // Both callbacks should have run despite the exception
    const ctx = engine.ctx;

    const first_result = try engine.eval_script(testing.allocator, "firstFired", "<check1>");
    try testing.expect(c.JSValueIsBoolean(ctx, first_result));
    try testing.expect(c.JSValueToBoolean(ctx, first_result));

    const second_result = try engine.eval_script(testing.allocator, "secondFired", "<check2>");
    try testing.expect(c.JSValueIsBoolean(ctx, second_result));
    try testing.expect(c.JSValueToBoolean(ctx, second_result));

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "cancel during callback execution" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let count = 0;
        \\let id = null;
        \\id = setInterval(() => {
        \\    count++;
        \\    if (count === 1) clearInterval(id);
        \\}, 10);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    const check_script = "count";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;

    var ex: c.JSValueRef = null;
    const n = c.JSValueToNumber(ctx, result, &ex);
    try testing.expect(ex == null);
    try testing.expectEqual(@as(f64, 1.0), n);

    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "multiple timers with different delays" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let order = [];
        \\setTimeout(() => { order.push(3); }, 30);
        \\setTimeout(() => { order.push(1); }, 10);
        \\setTimeout(() => { order.push(2); }, 20);
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");
    runtime.run();

    // Check order is correct [1, 2, 3]
    const check_script = "JSON.stringify(order)";
    const result = try engine.eval_script(testing.allocator, check_script, "<check>");
    const ctx = engine.ctx;

    var ex: c.JSValueRef = null;
    const str = c.JSValueToStringCopy(ctx, result, &ex);
    defer c.JSStringRelease(str);
    try testing.expect(ex == null);

    const max_size = c.JSStringGetMaximumUTF8CStringSize(str);
    const buf = try testing.allocator.alloc(u8, max_size);
    defer testing.allocator.free(buf);
    _ = c.JSStringGetUTF8CString(str, buf.ptr, max_size);

    try testing.expect(std.mem.startsWith(u8, buf, "[1,2,3]"));
    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}

test "GC protection for multiple timers" {
    const testing = std.testing;

    var engine = Engine.init();
    defer engine.deinit();

    var runtime = try Runtime.init(testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\for (let i = 0; i < 10; i++) {
        \\    setTimeout(() => {}, i * 10, "arg1", "arg2", "arg3");
        \\}
    ;

    _ = try engine.eval_script(testing.allocator, script, "<test>");

    // Should have 10 timers * (1 callback + 3 args) = 40 protected values
    try testing.expectEqual(@as(usize, 40), runtime.protected_count);

    runtime.run();

    // All should be cleaned up after execution
    try testing.expectEqual(@as(usize, 0), runtime.protected_count);
}
