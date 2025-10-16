# libxev: The Practical Guide

The documentation that the README and man pages didn't give you.

## Table of Contents

1. [Core Concepts](#core-concepts)
2. [The Completion/Callback Model](#the-completioncallback-model)
3. [Loop Lifecycle](#loop-lifecycle)
4. [High-Level Watchers](#high-level-watchers)
5. [Backend Differences](#backend-differences)
6. [Memory Management](#memory-management)
7. [Common Patterns](#common-patterns)
8. [Performance Tips](#performance-tips)
9. [Debugging & Testing](#debugging--testing)

---

## Core Concepts

### The Three Pillars

libxev is built around three core types:

1. **Loop** - The event loop that manages all async operations
2. **Completion** - A stable pointer representing one async operation
3. **Callback** - Invoked when a completion's operation finishes

```zig
const xev = @import("xev");

// Initialize the loop
var loop = try xev.Loop.init(.{});
defer loop.deinit();

// Create a completion (must have stable pointer)
var c: xev.Completion = .{};

// Schedule an operation with a callback
const timer = try xev.Timer.init();
timer.run(&loop, &c, 1000, void, null, myCallback);

// Run the loop
try loop.run(.until_done);

fn myCallback(
    userdata: ?*void,
    loop: *xev.Loop,
    comp: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    result catch |err| {
        std.log.err("Timer error: {}", .{err});
        return .disarm;
    };
    std.log.info("Timer fired!", .{});
    return .disarm;  // or .rearm to repeat
}
```

### Key Insight: Completions Are Reusable

A `Completion` is **NOT** consumed when used. It's a reusable handle that can be:
- Used multiple times sequentially (after returning `.disarm`)
- Re-armed automatically (by returning `.rearm`)
- Canceled mid-flight
- Inspected for state (`.dead` or `.active`)

Think of it like a "ticket" you hand to the loop. The loop processes it and hands it back via the callback.

---

## The Completion/Callback Model

### Anatomy of an Async Operation

Every async operation follows this pattern:

```zig
// 1. Initialize the watcher (Timer, File, TCP, etc.)
const watcher = try xev.Timer.init();

// 2. Create a stable completion
var completion: xev.Completion = .{};

// 3. Configure and add to loop
watcher.run(
    &loop,           // The event loop
    &completion,     // Stable pointer to completion
    1000,            // Watcher-specific params (e.g., delay_ms)
    MyContext,       // Userdata type
    &my_context,     // Userdata pointer
    callback_fn,     // Callback function
);

// 4. Loop processes and invokes callback
// 5. Callback returns .disarm or .rearm
```

### Callback Signature

All callbacks follow this signature (parameters vary by watcher):

```zig
fn callback(
    userdata: ?*YourType,           // Your context
    loop: *xev.Loop,                // The loop (for scheduling more work)
    completion: *xev.Completion,    // The completion that fired
    result: WatcherError!ReturnType // Operation result (error union)
) xev.CallbackAction {
    // Handle result
    result catch |err| {
        // Error handling
        return .disarm;
    };

    // Success path
    return .disarm;  // Done, completion is now "dead"
    // or
    return .rearm;   // Repeat operation with same parameters
}
```

### CallbackAction: .disarm vs .rearm

**`.disarm`**:
- Operation complete
- Completion is marked `.dead`
- Safe to reuse completion for new operation
- Loop's active count decrements

**`.rearm`**:
- **Repeat the exact same operation**
- Completion stays `.active`
- Parameters are **NOT** changed
- Useful for: interval timers, continuous reads, persistent watchers

**Critical caveat**: `.rearm` repeats with **original parameters**. For timers, this means:
- One-shot timer: Absolute timestamp → will fire immediately if in past
- Use `Timer.reset()` to change timing for intervals

---

## Loop Lifecycle

### Initialization

```zig
var loop = try xev.Loop.init(.{
    .entries = 256,              // Submission queue size (io_uring only)
    .thread_pool = &threadpool,  // Optional, backend-specific
});
defer loop.deinit();
```

**Backend-specific notes**:
- **io_uring**: `entries` sets SQ/CQ ring size (default 256)
- **epoll/kqueue**: `entries` ignored
- **ThreadPool**: Only used by epoll and kqueue (file I/O), ignored by io_uring

### Run Modes

```zig
pub const RunMode = enum {
    /// Non-blocking: process ready completions, return immediately
    no_wait,

    /// Blocking: wait for at least one completion, then return
    once,

    /// Blocking: run until loop.active == 0 (all completions done)
    until_done,
};
```

**Usage patterns**:

```zig
// Typical: run until all work is done
try loop.run(.until_done);

// Game loop: process events without blocking
while (true) {
    try loop.run(.no_wait);
    update_game_state();
    render_frame();
}

// Server: process one batch of I/O, do other work
while (true) {
    try loop.run(.once);
    process_background_tasks();
}
```

### Active Tracking

The loop automatically tracks active completions:

```zig
// When you call watcher.run() or loop.add()
loop.active += 1;  // Internally

// When callback fires
loop.active -= 1;  // Internally

// loop.run(.until_done) exits when loop.active == 0
```

**You don't need to track this yourself!** The loop knows when it's done.

### Stopping the Loop

```zig
// From any thread, including callbacks:
loop.stop();

// This sets loop.flags.stopped = true
// Next loop.run() iteration will exit immediately
```

---

## High-Level Watchers

libxev provides high-level abstractions ("watchers") for common operations. Each watcher manages completions for you but follows the same Completion/Callback pattern.

### Timer

**One-shot timer**:

```zig
const timer = try xev.Timer.init();
defer timer.deinit();

var c: xev.Completion = .{};
timer.run(&loop, &c, 1000, void, null, (struct {
    fn callback(
        _: ?*void,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch return .disarm;
        std.log.info("Timer fired after 1 second", .{});
        return .disarm;
    }
}).callback);
```

**Interval timer (wrong way)**:

```zig
// ❌ WRONG: .rearm uses absolute timestamp, fires immediately
timer.run(&loop, &c, 1000, void, null, (struct {
    fn callback(...) xev.CallbackAction {
        std.log.info("Tick", .{});
        return .rearm;  // ❌ Will fire immediately!
    }
}).callback);
```

**Interval timer (correct way)**:

```zig
// ✅ CORRECT: Use .rearm for true intervals, but reschedule inside callback
timer.run(&loop, &c, 1000, TimerContext, &ctx, (struct {
    fn callback(
        ud: ?*TimerContext,
        l: *xev.Loop,
        c: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        result catch return .disarm;

        ud.?.tick_count += 1;
        if (ud.?.tick_count < 10) {
            // Reschedule for next interval
            const t = try xev.Timer.init();
            t.run(l, c, 1000, TimerContext, ud, @This().callback);
            return .disarm;  // Old timer is disarmed
        }
        return .disarm;  // Done after 10 ticks
    }
}).callback);
```

**Canceling a timer**:

```zig
var c_timer: xev.Completion = .{};
var c_cancel: xev.Completion = .{};

// Start timer
timer.run(&loop, &c_timer, 5000, void, null, timerCallback);

// Cancel it before it fires
timer.cancel(&loop, &c_timer, &c_cancel, void, null, cancelCallback);

// Original callback fires with error.Canceled
// Cancel callback confirms cancellation
```

### File

File operations may run on threadpool (epoll/kqueue) or async kernel (io_uring).

**Reading a file**:

```zig
const file = try xev.File.init(std.fs.File.openRead("test.txt"));
defer file.deinit();

var buffer: [4096]u8 = undefined;
var c: xev.Completion = .{};

file.read(
    &loop,
    &c,
    .{ .slice = &buffer },  // ReadBuffer
    MyContext,
    &ctx,
    (struct {
        fn callback(
            ud: ?*MyContext,
            l: *xev.Loop,
            c: *xev.Completion,
            f: xev.File,
            buf: xev.ReadBuffer,
            result: xev.ReadError!usize,
        ) xev.CallbackAction {
            const bytes_read = result catch |err| {
                std.log.err("Read failed: {}", .{err});
                return .disarm;
            };

            if (bytes_read == 0) {
                std.log.info("EOF reached", .{});
                return .disarm;
            }

            // Process data
            const data = buf.slice[0..bytes_read];
            std.log.info("Read {d} bytes: {s}", .{bytes_read, data});

            return .disarm;  // For file reads, always .disarm
        }
    }).callback,
);
```

**Writing a file**:

```zig
const file = try xev.File.init(std.fs.File.createNew("output.txt"));
const data = "Hello, world!";

file.write(
    &loop,
    &c,
    .{ .slice = data },  // WriteBuffer
    MyContext,
    &ctx,
    writeCallback,
);
```

**Positioned I/O** (pread/pwrite):

```zig
// Read at specific offset (doesn't move file cursor)
file.pread(&loop, &c, .{ .slice = &buffer }, offset, MyContext, &ctx, callback);

// Write at specific offset
file.pwrite(&loop, &c, .{ .slice = data }, offset, MyContext, &ctx, callback);
```

### TCP

**Server**:

```zig
const addr = try std.net.Address.parseIp4("127.0.0.1", 8080);
const server = try xev.TCP.init(addr);
try server.bind(addr);
try server.listen(128);

var c_accept: xev.Completion = .{};
server.accept(&loop, &c_accept, ServerContext, &ctx, (struct {
    fn callback(
        ud: ?*ServerContext,
        l: *xev.Loop,
        c: *xev.Completion,
        result: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        const client = result catch |err| {
            std.log.err("Accept failed: {}", .{err});
            return .rearm;  // Keep accepting
        };

        std.log.info("Client connected", .{});
        // Handle client (read/write)
        handle_client(ud, l, client);

        return .rearm;  // Accept next connection
    }
}).callback);
```

**Client**:

```zig
const addr = try std.net.Address.parseIp4("127.0.0.1", 8080);
const client = try xev.TCP.init(addr);

var c_connect: xev.Completion = .{};
client.connect(&loop, &c_connect, addr, ClientContext, &ctx, (struct {
    fn callback(
        ud: ?*ClientContext,
        l: *xev.Loop,
        c: *xev.Completion,
        socket: xev.TCP,
        result: xev.ConnectError!void,
    ) xev.CallbackAction {
        result catch |err| {
            std.log.err("Connect failed: {}", .{err});
            return .disarm;
        };

        std.log.info("Connected to server", .{});
        // Now read/write
        return .disarm;
    }
}).callback);
```

**Reading from TCP**:

```zig
var buffer: [4096]u8 = undefined;
socket.read(&loop, &c, .{ .slice = &buffer }, Ctx, &ctx, (struct {
    fn callback(
        ud: ?*Ctx,
        l: *xev.Loop,
        c: *xev.Completion,
        s: xev.TCP,
        buf: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const n = result catch |err| switch (err) {
            error.EOF => {
                std.log.info("Connection closed", .{});
                return .disarm;
            },
            else => {
                std.log.err("Read error: {}", .{err});
                return .disarm;
            },
        };

        const data = buf.slice[0..n];
        std.log.info("Received: {s}", .{data});

        return .rearm;  // Keep reading
    }
}).callback);
```

**Writing to TCP**:

```zig
const msg = "HTTP/1.1 200 OK\r\n\r\nHello!";
socket.write(&loop, &c, .{ .slice = msg }, Ctx, &ctx, writeCallback);
```

### UDP

**Server (recvfrom)**:

```zig
const addr = try std.net.Address.parseIp4("0.0.0.0", 8080);
const socket = try xev.UDP.init(addr);
try socket.bind(addr);

var state: xev.UDP.State = undefined;
var buffer: [1500]u8 = undefined;

socket.read(&loop, &c, &state, .{ .slice = &buffer }, Ctx, &ctx, (struct {
    fn callback(
        ud: ?*Ctx,
        l: *xev.Loop,
        c: *xev.Completion,
        s: *xev.UDP.State,
        from_addr: std.net.Address,
        sock: xev.UDP,
        buf: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const n = result catch |err| {
            std.log.err("Recv error: {}", .{err});
            return .rearm;
        };

        std.log.info("Received {d} bytes from {}", .{n, from_addr});

        return .rearm;  // Keep receiving
    }
}).callback);
```

**Client (sendto)**:

```zig
const target = try std.net.Address.parseIp4("127.0.0.1", 8080);
const socket = try xev.UDP.init(target);

const msg = "Hello, UDP!";
socket.write(&loop, &c, target, .{ .slice = msg }, Ctx, &ctx, writeCallback);
```

### Async (Cross-Thread Wakeup)

Wake up the event loop from another thread:

```zig
// Main thread
var async_wakeup = try xev.Async.init();
defer async_wakeup.deinit();

var c: xev.Completion = .{};
async_wakeup.wait(&loop, &c, Ctx, &ctx, (struct {
    fn callback(
        ud: ?*Ctx,
        l: *xev.Loop,
        c: *xev.Completion,
        result: xev.Async.WaitError!void,
    ) xev.CallbackAction {
        result catch return .disarm;
        std.log.info("Wakeup received!", .{});
        return .rearm;  // Wait for next wakeup
    }
}).callback);

// Worker thread
try async_wakeup.notify();  // Wakes up main thread
```

**Key notes**:
- Messages may be coalesced (multiple `notify()` → one `wait()` callback)
- Thread-safe: `notify()` can be called from any thread
- Backend-specific:
  - Linux: uses `eventfd`
  - macOS: uses mach ports
  - Windows: uses IOCP notifications

---

## Backend Differences

libxev abstracts multiple event notification systems. Understanding backend differences helps you write efficient code.

### Backend Selection

```zig
// Default backend for your platform
const xev = @import("xev");
// Linux: io_uring (if available), else epoll
// macOS/BSD: kqueue
// Windows: IOCP

// Specific backend
const xev = @import("xev").IO_Uring;
const xev = @import("xev").Epoll;
const xev = @import("xev").Kqueue;
const xev = @import("xev").IOCP;

// Runtime detection (dynamic)
const xev = @import("xev").Dynamic;
if (xev.dynamic) try xev.detect();
```

### Feature Matrix

| Backend | Timers | File I/O | TCP/UDP | Notes |
|---------|--------|----------|---------|-------|
| **io_uring** (Linux 5.1+) | Kernel async | Kernel async | Kernel async | Best performance, no threadpool needed |
| **epoll** (Linux) | timerfd | **Threadpool** | Kernel async | Fallback for old kernels |
| **kqueue** (macOS/BSD) | kevent | **Threadpool** | Kernel async | macOS standard |
| **IOCP** (Windows) | Thread timers | Kernel async | Kernel async | Windows native |

### ThreadPool Considerations

**When it's used**:
```zig
// epoll and kqueue use threadpool for file I/O
switch (xev.backend) {
    .epoll, .kqueue => {
        // File operations go to threadpool
        var tp = xev.ThreadPool.init(.{});
        defer { tp.shutdown(); tp.deinit(); }

        var loop = try xev.Loop.init(.{ .thread_pool = &tp });
    },
    .io_uring, .iocp => {
        // Kernel handles file I/O, no threadpool needed
        var loop = try xev.Loop.init(.{});
    },
}
```

**Don't create it if you don't need it**:
```zig
// ❌ WRONG: Wastes resources on io_uring
var tp = xev.ThreadPool.init(.{});  // Creates threads unnecessarily
var loop = try xev.Loop.init(.{ .thread_pool = &tp });

// ✅ CORRECT: Conditional
const tp = switch (xev.backend) {
    .epoll, .kqueue => try xev.ThreadPool.init(.{}),
    else => null,
};
defer if (tp) |t| { t.shutdown(); t.deinit(); }

var loop = try xev.Loop.init(.{
    .thread_pool = if (tp) |*t| t else null,
});
```

### Non-Blocking Sockets

```zig
// io_uring: uses BLOCKING sockets (no EAGAIN spam)
// epoll/kqueue/iocp: uses NON-BLOCKING sockets
```

This is handled automatically by watchers like `xev.TCP`, but if you're using raw fds, be aware.

---

## Memory Management

### Completion Lifetime

**Critical rule**: Completions must have **stable pointers** while active.

```zig
// ❌ WRONG: Stack-allocated completion goes out of scope
fn bad_example(loop: *xev.Loop) void {
    var c: xev.Completion = .{};
    const timer = try xev.Timer.init();
    timer.run(&loop, &c, 1000, void, null, callback);
    // c is destroyed when function returns, but timer is still active!
}

// ✅ CORRECT: Completion lives as long as needed
const Context = struct {
    completion: xev.Completion = .{},
    timer: xev.Timer,
};

fn good_example(loop: *xev.Loop, ctx: *Context) void {
    ctx.timer.run(&loop, &ctx.completion, 1000, Context, ctx, callback);
    // ctx (and ctx.completion) must outlive the async operation
}
```

**Common patterns**:

1. **Embed in context struct**:
```zig
const FileReadContext = struct {
    completion: xev.Completion = .{},
    file: xev.File,
    buffer: [4096]u8,
};
```

2. **Allocate on heap**:
```zig
const ctx = try allocator.create(Context);
// Use in async operation
// Free in callback after .disarm
```

3. **Static storage for globals**:
```zig
var global_completion: xev.Completion = .{};
```

### Userdata Ownership

The userdata pointer is **opaque** to libxev. You own it.

```zig
const MyContext = struct {
    name: []const u8,
    count: usize,
};

fn schedule(loop: *xev.Loop, allocator: Allocator) !void {
    const ctx = try allocator.create(MyContext);
    ctx.* = .{ .name = "Timer", .count = 0 };

    var c: xev.Completion = .{};
    timer.run(&loop, &c, 1000, MyContext, ctx, callback);
}

fn callback(
    ud: ?*MyContext,
    l: *xev.Loop,
    c: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    defer allocator.destroy(ud.?);  // ✅ Clean up
    result catch return .disarm;

    std.log.info("{s}: fired {d} times", .{ud.?.name, ud.?.count});
    return .disarm;
}
```

### GC Integration (JavaScript, etc.)

When embedding in a GC'd language:

```zig
// Protect JS callback from GC
JSValueProtect(ctx, js_callback);

// Schedule operation with callback

// In callback: invoke JS, then unprotect
JSValueUnprotect(ctx, js_callback);
```

**Track protection count** to catch leaks:

```zig
const Runtime = struct {
    protected_count: usize = 0,

    fn protect(self: *Runtime, value: JSValue) void {
        JSValueProtect(self.ctx, value);
        self.protected_count += 1;
    }

    fn unprotect(self: *Runtime, value: JSValue) void {
        JSValueUnprotect(self.ctx, value);
        self.protected_count -= 1;
    }

    pub fn deinit(self: *Runtime) void {
        std.debug.assert(self.protected_count == 0);  // Catch leaks!
        // ...
    }
};
```

---

## Common Patterns

### Pattern 1: Promise from Completion

Map libxev Completion/Callback to async/await or Promise-style APIs:

```zig
const PromiseContext = struct {
    runtime: *Runtime,
    promise_resolve: JSObjectRef,
    promise_reject: JSObjectRef,
    completion: xev.Completion = .{},
    timer: xev.Timer,
};

fn setTimeout(ms: u64) JSValue {
    const ctx = try allocator.create(PromiseContext);
    ctx.* = .{
        .runtime = runtime,
        .promise_resolve = /* create promise */,
        .promise_reject = /* create promise */,
        .timer = try xev.Timer.init(),
    };

    // Protect promise resolvers from GC
    JSValueProtect(js_ctx, ctx.promise_resolve);
    JSValueProtect(js_ctx, ctx.promise_reject);

    // Schedule timer
    ctx.timer.run(&loop, &ctx.completion, ms, PromiseContext, ctx, (struct {
        fn callback(
            ud: ?*PromiseContext,
            l: *xev.Loop,
            c: *xev.Completion,
            result: xev.Timer.RunError!void,
        ) xev.CallbackAction {
            defer {
                JSValueUnprotect(js_ctx, ud.?.promise_resolve);
                JSValueUnprotect(js_ctx, ud.?.promise_reject);
                allocator.destroy(ud.?);
            }

            if (result) |_| {
                // Resolve promise
                resolve_promise(ud.?.promise_resolve);
            } else |err| {
                // Reject promise
                reject_promise(ud.?.promise_reject, err);
            }

            return .disarm;
        }
    }).callback);

    return promise;  // Return to JavaScript
}
```

### Pattern 2: Operation Chaining

Schedule new operations from callbacks:

```zig
fn read_then_write(ctx: *Context, loop: *xev.Loop) void {
    // Step 1: Read file
    ctx.file.read(&loop, &ctx.c_read, .{ .slice = &ctx.buffer }, Context, ctx, (struct {
        fn callback(
            ud: ?*Context,
            l: *xev.Loop,
            c: *xev.Completion,
            f: xev.File,
            buf: xev.ReadBuffer,
            result: xev.ReadError!usize,
        ) xev.CallbackAction {
            const n = result catch |err| {
                std.log.err("Read failed: {}", .{err});
                return .disarm;
            };

            // Step 2: Write to stdout
            const stdout = std.io.getStdOut();
            const out_file = xev.File.initFd(stdout.handle);
            out_file.write(
                l,
                &ud.?.c_write,  // Different completion!
                .{ .slice = buf.slice[0..n] },
                Context,
                ud,
                write_callback,
            );

            return .disarm;
        }
    }).callback);
}
```

### Pattern 3: Multiple Concurrent Operations

Each operation needs its own completion:

```zig
const Context = struct {
    completions: [10]xev.Completion = [_]xev.Completion{.{}} ** 10,
    timers: [10]xev.Timer,
};

fn schedule_many(ctx: *Context, loop: *xev.Loop) !void {
    for (&ctx.timers, &ctx.completions, 0..) |*timer, *comp, i| {
        timer.* = try xev.Timer.init();
        timer.run(loop, comp, i * 100, usize, @ptrFromInt(i), callback);
    }
}
```

### Pattern 4: Graceful Shutdown

```zig
const Server = struct {
    loop: xev.Loop,
    running: bool = true,

    fn handle_signal(sig: c_int) callconv(.c) void {
        _ = sig;
        global_server.running = false;
        global_server.loop.stop();
    }

    pub fn run(self: *Server) !void {
        // Install signal handler
        try std.posix.sigaction(std.posix.SIG.INT, &.{
            .handler = .{ .handler = handle_signal },
            .mask = std.posix.empty_sigset,
            .flags = 0,
        }, null);

        // Run until Ctrl-C
        while (self.running) {
            self.loop.run(.once) catch break;
        }

        // Cleanup
        std.log.info("Shutting down gracefully...", .{});
    }
};
```

---

## Performance Tips

### 1. Batch Operations

Submit multiple operations before calling `loop.run()`:

```zig
// ✅ GOOD: Batch submit
for (timers) |*t, *c| {
    t.run(&loop, c, 1000, void, null, callback);
    // loop.add() is called, but loop.submit() is not
}
try loop.run(.once);  // Submits all at once

// ❌ BAD: Submit one at a time
for (timers) |*t, *c| {
    t.run(&loop, c, 1000, void, null, callback);
    try loop.run(.once);  // Syscall per operation!
}
```

### 2. Reuse Completions

```zig
// ✅ GOOD: Reuse after .disarm
fn callback(...) xev.CallbackAction {
    process_data();
    return .disarm;
}

// Later, same completion
timer.run(&loop, &same_completion, 1000, ...);  // ✅ OK
```

### 3. Avoid Unnecessary Allocations

```zig
// ❌ BAD: Allocate per operation
const ctx = try allocator.create(Context);
timer.run(&loop, &ctx.completion, 1000, Context, ctx, callback);

// ✅ GOOD: Reuse context
const global_ctx = ...;  // Static or long-lived
timer.run(&loop, &global_ctx.completion, 1000, Context, &global_ctx, callback);
```

### 4. Use .rearm for Continuous Operations

```zig
// ✅ GOOD: Accept loop with .rearm
server.accept(&loop, &c, Ctx, &ctx, (struct {
    fn callback(...) xev.CallbackAction {
        handle_client(client);
        return .rearm;  // No re-scheduling overhead
    }
}).callback);

// ❌ BAD: Re-schedule manually
server.accept(&loop, &c, Ctx, &ctx, (struct {
    fn callback(ud, l, c, result) xev.CallbackAction {
        handle_client(result catch return .disarm);
        // Re-schedule
        server.accept(l, c, Ctx, ud, @This().callback);
        return .disarm;
    }
}).callback);
```

### 5. Backend-Aware Initialization

```zig
// ✅ GOOD: Check backend before creating threadpool
const tp = if (xev.backend == .epoll or xev.backend == .kqueue)
    xev.ThreadPool.init(.{})
else
    null;
```

### 6. Benchmark: million-timers.zig

The included benchmark schedules **10 million timers**:

```bash
$ zig build run-bench-million-timers
# io_uring: ~0.5s init, ~2s dispatch
# epoll:    ~1s init, ~8s dispatch
```

---

## Debugging & Testing

### Checking Completion State

```zig
const state = completion.state();  // .dead or .active
std.debug.assert(state == .dead);  // Safe to reuse
```

### Detecting Active Leaks

```zig
try loop.run(.until_done);
if (loop.active > 0) {
    std.log.warn("Leaked {d} active completions!", .{loop.active});
}
```

### Testing with FakeClock

For deterministic timer tests:

```zig
const FakeClock = struct {
    now_ns: u64 = 0,

    fn now(ptr: *anyopaque) u64 {
        const self: *FakeClock = @ptrCast(@alignCast(ptr));
        return self.now_ns;
    }
};

var clock = FakeClock{};
var loop = try xev.Loop.init(.{});

// ... schedule timers ...

// Advance time
clock.now_ns += 1_000_000_000;  // +1 second
try loop.run(.no_wait);  // Process timers due at new time
```

### Logging Backend

```zig
std.log.info("Using backend: {}", .{xev.backend});
// Prints: io_uring, epoll, kqueue, iocp, or wasi_poll
```

### Running Tests

```bash
zig build test  # Runs all backend-specific tests
```

---

## Real-World Examples

### Example 1: Async File Copy with Progress

```zig
const CopyContext = struct {
    allocator: Allocator,
    src: xev.File,
    dst: xev.File,
    buffer: [8192]u8,
    c_read: xev.Completion = .{},
    c_write: xev.Completion = .{},
    total_bytes: usize = 0,
};

fn async_copy(loop: *xev.Loop, src_path: []const u8, dst_path: []const u8) !void {
    const ctx = try allocator.create(CopyContext);
    defer allocator.destroy(ctx);

    ctx.* = .{
        .allocator = allocator,
        .src = try xev.File.init(try std.fs.cwd().openFile(src_path, .{})),
        .dst = try xev.File.init(try std.fs.cwd().createFile(dst_path, .{})),
        .buffer = undefined,
    };

    // Start read
    ctx.src.read(loop, &ctx.c_read, .{ .slice = &ctx.buffer }, CopyContext, ctx, read_callback);

    try loop.run(.until_done);
    std.log.info("Copied {d} bytes", .{ctx.total_bytes});
}

fn read_callback(
    ud: ?*CopyContext,
    l: *xev.Loop,
    c: *xev.Completion,
    f: xev.File,
    buf: xev.ReadBuffer,
    result: xev.ReadError!usize,
) xev.CallbackAction {
    const ctx = ud.?;
    const n = result catch |err| {
        std.log.err("Read failed: {}", .{err});
        return .disarm;
    };

    if (n == 0) {
        // EOF
        std.log.info("Copy complete", .{});
        return .disarm;
    }

    // Write what we read
    ctx.dst.write(l, &ctx.c_write, .{ .slice = buf.slice[0..n] }, CopyContext, ctx, write_callback);

    return .disarm;
}

fn write_callback(
    ud: ?*CopyContext,
    l: *xev.Loop,
    c: *xev.Completion,
    f: xev.File,
    buf: xev.WriteBuffer,
    result: xev.WriteError!usize,
) xev.CallbackAction {
    const ctx = ud.?;
    const n = result catch |err| {
        std.log.err("Write failed: {}", .{err});
        return .disarm;
    };

    ctx.total_bytes += n;

    // Continue reading
    ctx.src.read(l, &ctx.c_read, .{ .slice = &ctx.buffer }, CopyContext, ctx, read_callback);

    return .disarm;
}
```

### Example 2: Simple HTTP Echo Server

```zig
const ServerContext = struct {
    loop: *xev.Loop,
    allocator: Allocator,
    server: xev.TCP,
    c_accept: xev.Completion = .{},
};

const ClientContext = struct {
    socket: xev.TCP,
    buffer: [4096]u8,
    c_read: xev.Completion = .{},
    allocator: Allocator,
};

fn start_server(loop: *xev.Loop, allocator: Allocator) !void {
    const addr = try std.net.Address.parseIp4("127.0.0.1", 8080);
    const server = try xev.TCP.init(addr);
    try server.bind(addr);
    try server.listen(128);

    const ctx = try allocator.create(ServerContext);
    ctx.* = .{
        .loop = loop,
        .allocator = allocator,
        .server = server,
    };

    std.log.info("Listening on {}", .{addr});

    server.accept(loop, &ctx.c_accept, ServerContext, ctx, accept_callback);
    try loop.run(.until_done);
}

fn accept_callback(
    ud: ?*ServerContext,
    l: *xev.Loop,
    c: *xev.Completion,
    result: xev.AcceptError!xev.TCP,
) xev.CallbackAction {
    const ctx = ud.?;
    const client = result catch |err| {
        std.log.err("Accept failed: {}", .{err});
        return .rearm;
    };

    std.log.info("Client connected", .{});

    // Spawn client handler
    const client_ctx = ctx.allocator.create(ClientContext) catch {
        std.log.err("OOM", .{});
        return .rearm;
    };
    client_ctx.* = .{
        .socket = client,
        .buffer = undefined,
        .allocator = ctx.allocator,
    };

    client.read(l, &client_ctx.c_read, .{ .slice = &client_ctx.buffer }, ClientContext, client_ctx, read_callback);

    return .rearm;  // Keep accepting
}

fn read_callback(
    ud: ?*ClientContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,
    buf: xev.ReadBuffer,
    result: xev.ReadError!usize,
) xev.CallbackAction {
    const ctx = ud.?;
    defer ctx.allocator.destroy(ctx);

    const n = result catch |err| switch (err) {
        error.EOF => {
            std.log.info("Client disconnected", .{});
            return .disarm;
        },
        else => {
            std.log.err("Read error: {}", .{err});
            return .disarm;
        },
    };

    const data = buf.slice[0..n];
    std.log.info("Received: {s}", .{data});

    // Echo back
    const response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nHello";
    s.write(l, c, .{ .slice = response }, ClientContext, ctx, write_callback);

    return .disarm;
}

fn write_callback(
    ud: ?*ClientContext,
    l: *xev.Loop,
    c: *xev.Completion,
    s: xev.TCP,
    buf: xev.WriteBuffer,
    result: xev.WriteError!usize,
) xev.CallbackAction {
    _ = result catch {};
    // Close connection after write
    return .disarm;
}
```

---

## Conclusion

**Key Takeaways**:

1. **One Completion per operation** - Don't multiplex
2. **Stable pointers required** - Completions must outlive their operations
3. **Callbacks return actions** - `.disarm` (done) or `.rearm` (repeat)
4. **Loop tracks active count** - Trust `loop.run(.until_done)`
5. **Backend matters** - io_uring doesn't need threadpool
6. **Use high-level watchers** - Timer, File, TCP, UDP, Async
7. **Memory is your responsibility** - libxev doesn't allocate for you

libxev is a **low-level, zero-allocation** event loop library. It gives you the building blocks, but you assemble the structure. This guide showed you how to hold the tools correctly.

Now go build something async! 🚀
