//! Timer implementation using libxev primitives directly.
//!
//! This module implements JavaScript timer APIs (setTimeout, setInterval, clearTimeout,
//! clearInterval) using individual xev.Timer instances per operation, following libxev's
//! Completion/Callback model. Each timer operation creates a TimerContext that manages
//! its lifecycle, JavaScript callback, arguments, and GC protection.
//!
//! Key features:
//! - Individual xev.Timer per setTimeout/setInterval (proper libxev usage)
//! - Cancellation support with safe cleanup during callback execution
//! - Proper GC protection for callbacks and arguments
//! - Interval timer support with automatic rescheduling
//! - Comprehensive test coverage

const std = @import("std");
const xev = @import("xev");
const bindings = @import("bindings.zig");
const c = bindings.c;
const Engine = @import("engine.zig").Engine;
const Runtime = @import("runtime.zig").Runtime;

/// Context for timer operations using libxev.Timer directly.
/// Each setTimeout/setInterval creates one TimerContext instance.
/// Manages JavaScript callback, arguments, libxev primitives, and lifecycle tracking.
pub const TimerContext = struct {
    runtime: *Runtime,

    // JavaScript callback and arguments
    js_callback: c.JSObjectRef,
    js_args: []c.JSValueRef,

    // Timer configuration
    delay_ms: u64,
    interval_ms: ?u32, // null = one-shot, Some(ms) = interval

    // libxev primitives
    timer: xev.Timer,
    completion: xev.Completion = .{},

    // Lifecycle tracking
    canceled: bool = false,
    in_callback: bool = false,

    /// Cleans up timer context, unprotecting JavaScript values from GC and freeing memory.
    /// Called after timer completes or is canceled.
    pub fn deinit(self: *TimerContext) void {
        const rt = self.runtime;
        const ctx = rt.engine.ctx;

        // Unprotect from GC
        c.JSValueUnprotect(ctx, self.js_callback);
        for (self.js_args) |arg| {
            c.JSValueUnprotect(ctx, arg);
        }
        rt.protected_count -= 1 + self.js_args.len;

        // Free memory
        rt.allocator.free(self.js_args);
        rt.allocator.destroy(self);
    }
};

/// Context for timer cancellation operations.
/// Used to track the cancellation of an active timer.
pub const TimerCancelContext = struct {
    completion: xev.Completion = .{},
    timer_ctx: *TimerContext,
};

/// Callback for timer operations using TimerContext.
/// Invoked by libxev when a timer fires. Handles both one-shot and interval timers.
/// For one-shot timers: invokes callback, cleans up, and disarms.
/// For interval timers: invokes callback, reschedules, and disarms (then resubmits).
/// Properly handles cancellation during callback execution.
pub fn timer_context_callback(
    userdata: ?*TimerContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = loop;
    _ = comp;

    const ctx = userdata.?;
    const runtime = ctx.runtime;

    // Check cancellation
    if (ctx.canceled) {
        ctx.deinit();
        return .disarm;
    }

    // Handle error
    result catch |err| {
        std.log.err("Timer error: {}", .{err});
        ctx.deinit();
        return .disarm;
    };

    // Mark as in callback (for cancellation safety)
    ctx.in_callback = true;

    // Invoke JavaScript callback
    runtime.invoke_js_callback(ctx.js_callback, ctx.js_args);

    // Clear in_callback flag (must be before potential deinit for interval timers)
    ctx.in_callback = false;

    // Check if canceled during callback
    if (ctx.canceled) {
        ctx.deinit();
        return .disarm;
    }

    // Handle interval timers
    // Just resubmit the timer - libxev will properly reinitialize the completion
    // through timer.run() -> loop.timer() which sets c.* = .{...}
    if (ctx.interval_ms) |interval| {
        ctx.delay_ms = interval;
        runtime.submit_timer(ctx);
        return .disarm;
    }

    // One-shot timer: clean up and disarm
    ctx.deinit();
    return .disarm;
}

/// Callback for timer cancellation operations.
/// Invoked by libxev after a cancel() request completes.
/// Marks the timer as canceled and cleans up if not currently executing callback.
pub fn timer_cancel_callback(
    userdata: ?*TimerCancelContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    result: xev.Timer.CancelError!void,
) xev.CallbackAction {
    _ = loop;
    _ = comp;

    const cancel_ctx = userdata.?;
    const timer_ctx = cancel_ctx.timer_ctx;

    // Handle cancellation result
    result catch |err| {
        std.log.warn("Timer cancel error: {} (timer may have already completed)", .{err});
    };

    // Mark the timer as canceled
    timer_ctx.canceled = true;

    // If not currently in callback, clean up now
    if (!timer_ctx.in_callback) {
        timer_ctx.deinit();
    }
    // Otherwise, cleanup will happen when callback finishes

    return .disarm;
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

    const runtime = Runtime.get_runtime_from_context(ctx) orelse {
        bindings.set_exception(ctx, exception, "Runtime not found");
        return c.JSValueMakeUndefined(ctx);
    };

    // Validate arguments
    if (argument_count < 1) {
        bindings.set_exception(ctx, exception, "setTimeout requires at least 1 argument");
        return c.JSValueMakeUndefined(ctx);
    }

    // Validate callback is function
    const cb = arguments[0];
    if (!c.JSValueIsObject(ctx, cb)) {
        bindings.set_exception(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }

    var ex: c.JSValueRef = null;
    const cb_obj = c.JSValueToObject(ctx, cb, &ex);
    if (ex != null or cb_obj == null or !c.JSObjectIsFunction(ctx, cb_obj)) {
        bindings.set_exception(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }

    // Coerce delay to u64 (default 0)
    const delay_ms: u64 = if (argument_count >= 2)
        bindings.js_value_to_u64(ctx, arguments[1]) orelse 0
    else
        0;

    // Capture variadic args (skip callback and delay)
    const args_start: usize = 2;
    const args_count = if (argument_count > args_start)
        argument_count - args_start
    else
        0;

    const args = runtime.allocator.alloc(c.JSValueRef, args_count) catch {
        bindings.set_exception(ctx, exception, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    var i: usize = 0;
    while (i < args_count) : (i += 1) {
        args[i] = arguments[args_start + i];
    }

    // Create timer context
    const timer_ctx = runtime.allocator.create(TimerContext) catch {
        runtime.allocator.free(args);
        bindings.set_exception(ctx, exception, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.destroy(timer_ctx);

    timer_ctx.* = .{
        .runtime = runtime,
        .js_callback = cb_obj,
        .js_args = args, // ownership transferred
        .delay_ms = delay_ms,
        .interval_ms = null, // one-shot timer
        .timer = xev.Timer.init() catch {
            runtime.allocator.free(args);
            runtime.allocator.destroy(timer_ctx);
            bindings.set_exception(ctx, exception, "Failed to initialize timer");
            return c.JSValueMakeUndefined(ctx);
        },
    };

    // Protect callback and args from GC
    c.JSValueProtect(ctx, cb_obj);
    for (args) |arg| {
        c.JSValueProtect(ctx, arg);
    }
    runtime.protected_count += 1 + args.len;

    // Submit timer via centralized method
    runtime.submit_timer(timer_ctx);

    // Return timer ID as pointer (cast to number)
    return c.JSValueMakeNumber(ctx, @floatFromInt(@intFromPtr(timer_ctx)));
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

    if (argumentCount < 1) {
        return c.JSValueMakeUndefined(ctx);
    }

    // Timer ID is actually a pointer to TimerContext
    const timer_id_num = bindings.js_value_to_u64(ctx, arguments[0]) orelse {
        return c.JSValueMakeUndefined(ctx);
    };
    const timer_ctx: *TimerContext = @ptrFromInt(timer_id_num);

    // Mark as canceled - the callback will check this and handle cleanup
    // We MUST let the callback run (even for canceled timers) because:
    // 1. libxev will still fire the completion
    // 2. The callback manages cleanup to avoid use-after-free
    timer_ctx.canceled = true;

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

    const runtime = Runtime.get_runtime_from_context(ctx) orelse {
        bindings.set_exception(ctx, exception, "Runtime not found");
        return c.JSValueMakeUndefined(ctx);
    };

    // Validate arguments
    if (argumentCount < 1) {
        bindings.set_exception(ctx, exception, "setInterval requires at least 1 argument");
        return c.JSValueMakeUndefined(ctx);
    }

    // Validate callback is function
    const cb = arguments[0];
    if (!c.JSValueIsObject(ctx, cb)) {
        bindings.set_exception(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }

    var ex: c.JSValueRef = null;
    const cb_obj = c.JSValueToObject(ctx, cb, &ex);
    if (ex != null or cb_obj == null or !c.JSObjectIsFunction(ctx, cb_obj)) {
        bindings.set_exception(ctx, exception, "Callback must be a function");
        return c.JSValueMakeUndefined(ctx);
    }

    // Coerce interval to u64 (default 0, but should be > 0 for intervals)
    const interval_ms_u64: u64 = if (argumentCount >= 2)
        bindings.js_value_to_u64(ctx, arguments[1]) orelse 0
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
        bindings.set_exception(ctx, exception, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    var i: usize = 0;
    while (i < args_count) : (i += 1) {
        args[i] = arguments[args_start + i];
    }

    // Create timer context for interval timer
    const timer_ctx = runtime.allocator.create(TimerContext) catch {
        runtime.allocator.free(args);
        bindings.set_exception(ctx, exception, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.destroy(timer_ctx);

    timer_ctx.* = .{
        .runtime = runtime,
        .js_callback = cb_obj,
        .js_args = args, // ownership transferred
        .delay_ms = interval_ms_u64,
        .interval_ms = interval_ms, // repeating timer
        .timer = xev.Timer.init() catch {
            runtime.allocator.free(args);
            runtime.allocator.destroy(timer_ctx);
            bindings.set_exception(ctx, exception, "Failed to initialize timer");
            return c.JSValueMakeUndefined(ctx);
        },
    };

    // Protect callback and args from GC
    c.JSValueProtect(ctx, cb_obj);
    for (args) |arg| {
        c.JSValueProtect(ctx, arg);
    }
    runtime.protected_count += 1 + args.len;

    // Submit timer via centralized method
    runtime.submit_timer(timer_ctx);

    // Return timer ID as pointer (cast to number)
    return c.JSValueMakeNumber(ctx, @floatFromInt(@intFromPtr(timer_ctx)));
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

/// Installs JavaScript timer APIs (setTimeout, clearTimeout, setInterval, clearInterval)
/// on the global object.
pub fn install_timers(runtime: *Runtime) !void {
    const engine = runtime.engine;

    // Register timer functions using Engine API
    const set_timeout_fn = engine.create_function("setTimeout", set_timeout_callback);
    try engine.set_global_object("setTimeout", set_timeout_fn);

    const clear_timeout_fn = engine.create_function("clearTimeout", clear_timeout_callback);
    try engine.set_global_object("clearTimeout", clear_timeout_fn);

    const set_interval_fn = engine.create_function("setInterval", set_interval_callback);
    try engine.set_global_object("setInterval", set_interval_fn);

    const clear_interval_fn = engine.create_function("clearInterval", clear_interval_callback);
    try engine.set_global_object("clearInterval", clear_interval_fn);
}

// Integration tests for JavaScript timer bindings
test "setTimeout fires callback once" {
    const testing = std.testing;

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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

    var engine = try Engine.init(std.testing.allocator);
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
