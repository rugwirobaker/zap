const std = @import("std");
const Allocator = std.mem.Allocator;
const PriorityQueue = std.PriorityQueue;
const AutoHashMap = std.AutoHashMap;
const ArrayList = std.ArrayList;

/// A scheduled timer entry tracked by the Scheduler.
/// Contains timing information and state for both one-shot and interval timers.
pub const Timer = struct {
    /// Unique identifier for this timer.
    id: u64,
    /// Absolute time in nanoseconds when this timer should fire.
    due_ns: u64,
    /// For interval timers, the repeat interval in milliseconds. Zero for one-shot timers.
    interval_ms: u32,
    /// Sequence number used for FIFO ordering of same-due-time timers.
    seq: u64,
    /// Flag indicating if this timer has been canceled (lazy removal).
    canceled: bool,
};

/// Generic interface for obtaining the current time in nanoseconds.
/// Allows custom time sources (e.g., FakeClock for testing, real time for production).
pub const NowContext = struct {
    /// Opaque pointer to the time source implementation.
    ptr: *anyopaque,
    /// Function pointer that returns current time in nanoseconds.
    nowFn: *const fn (ptr: *anyopaque) u64,

    /// Returns the current time in nanoseconds by calling the implementation.
    pub fn call(self: NowContext) u64 {
        return self.nowFn(self.ptr);
    }
};

/// Priority queue-based timer scheduler.
/// Manages one-shot and interval timers with nanosecond precision.
/// Timers are ordered by due time, with FIFO ordering for same-due-time timers via sequence numbers.
/// Supports lazy cancellation where canceled timers remain in the heap until popped.
pub const Scheduler = struct {
    allocator: Allocator,
    heap: PriorityQueue(Timer, void, timer_less),
    timers: AutoHashMap(u64, *Timer),
    next_id: u64,
    next_seq: u64,
    now_ctx: NowContext,

    fn timer_less(context: void, a: Timer, b: Timer) std.math.Order {
        _ = context;
        if (a.due_ns != b.due_ns) {
            return std.math.order(a.due_ns, b.due_ns);
        }
        return std.math.order(a.seq, b.seq);
    }

    /// Creates a new Scheduler with the given allocator and time source.
    /// Returns an error if memory allocation fails.
    pub fn init(allocator: Allocator, now_ctx: NowContext) !*Scheduler {
        const self = try allocator.create(Scheduler);
        self.* = .{
            .allocator = allocator,
            .heap = PriorityQueue(Timer, void, timer_less).init(allocator, {}),
            .timers = AutoHashMap(u64, *Timer).init(allocator),
            .next_id = 1,
            .next_seq = 1,
            .now_ctx = now_ctx,
        };
        return self;
    }

    /// Cleans up all timers and frees the scheduler.
    /// Must be called to avoid memory leaks.
    pub fn deinit(self: *Scheduler) void {
        while (self.heap.removeOrNull()) |timer| {
            if (self.timers.fetchRemove(timer.id)) |entry| {
                self.allocator.destroy(entry.value);
            }
        }
        self.heap.deinit();
        self.timers.deinit();
        self.allocator.destroy(self);
    }

    /// Schedules a new timer to fire after `delay_ms` milliseconds.
    /// If `interval_ms` is non-zero, the timer will repeat at that interval.
    /// Returns the unique timer ID, which can be used with `cancel()`.
    pub fn schedule(self: *Scheduler, delay_ms: u64, interval_ms: u32) !u64 {
        const timer = try self.allocator.create(Timer);
        const now = self.now_ctx.call();

        timer.* = .{
            .id = self.next_id,
            .due_ns = calculate_due(now, delay_ms),
            .interval_ms = interval_ms,
            .seq = self.next_seq,
            .canceled = false,
        };

        self.next_id += 1;
        self.next_seq += 1;

        try self.heap.add(timer.*);
        try self.timers.put(timer.id, timer);

        return timer.id;
    }

    /// Marks a timer as canceled using lazy removal.
    /// The timer remains in the heap but will be skipped when popped.
    /// Returns true if the timer existed, false otherwise.
    pub fn cancel(self: *Scheduler, id: u64) bool {
        if (self.timers.get(id)) |timer| {
            timer.canceled = true;
            return true;
        }
        return false;
    }

    /// Returns all timers that are due at or before `now_ns`.
    /// Canceled timers are automatically cleaned up and not returned.
    /// Caller is responsible for freeing the returned ArrayList and destroying timer pointers.
    pub fn pop_due(self: *Scheduler, now_ns: u64) !ArrayList(*Timer) {
        var result: ArrayList(*Timer) = .{};

        while (self.heap.peek()) |top_timer| {
            if (top_timer.due_ns > now_ns) {
                break;
            }

            _ = self.heap.remove();
            const timer_ptr = self.timers.get(top_timer.id).?;
            _ = self.timers.remove(top_timer.id);

            if (timer_ptr.canceled) {
                self.allocator.destroy(timer_ptr);
                continue;
            }

            try result.append(self.allocator, timer_ptr);
        }

        return result;
    }

    /// Re-schedules an interval timer for its next execution.
    /// `timer.interval_ms` must be non-zero.
    /// The timer's due time is updated and it's re-added to the heap with a new sequence number.
    pub fn reschedule(self: *Scheduler, timer: *Timer, now_ns: u64) !void {
        std.debug.assert(timer.interval_ms > 0);

        timer.due_ns = now_ns + ms_to_ns(timer.interval_ms);
        timer.seq = self.next_seq;
        self.next_seq += 1;

        try self.heap.add(timer.*);
        try self.timers.put(timer.id, timer);
    }

    /// Returns the number of timers in the scheduler (including canceled ones).
    pub fn count(self: *Scheduler) usize {
        return self.heap.count();
    }
};

fn ms_to_ns(ms: u64) u64 {
    const max_ms = std.math.maxInt(u64) / 1_000_000;
    if (ms > max_ms) return std.math.maxInt(u64);
    return ms * 1_000_000;
}

fn calculate_due(now_ns: u64, delay_ms: u64) u64 {
    const delay_ns = ms_to_ns(delay_ms);
    return std.math.add(u64, now_ns, delay_ns) catch std.math.maxInt(u64);
}

/// Test helper that provides a controllable time source.
/// Useful for deterministic timer testing without real time delays.
pub const FakeClock = struct {
    /// Current simulated time in nanoseconds.
    now: u64 = 0,

    /// Advances the simulated time by `ms` milliseconds.
    pub fn advance(self: *FakeClock, ms: u64) void {
        self.now += ms * 1_000_000;
    }

    fn now_fn_impl(ptr: *anyopaque) u64 {
        const self: *FakeClock = @ptrCast(@alignCast(ptr));
        return self.now;
    }

    /// Returns a NowContext that uses this FakeClock as the time source.
    pub fn context(self: *FakeClock) NowContext {
        return .{
            .ptr = self,
            .nowFn = now_fn_impl,
        };
    }
};

test "single timer fires at correct time" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    const id = try scheduler.schedule(100, 0);
    try testing.expect(scheduler.count() == 1);

    clock.advance(50);
    {
        var due = try scheduler.pop_due(clock.context().call());
        defer due.deinit(testing.allocator);
        try testing.expect(due.items.len == 0);
    }

    clock.advance(50);
    {
        var due = try scheduler.pop_due(clock.context().call());
        defer {
            for (due.items) |timer| {
                testing.allocator.destroy(timer);
            }
            due.deinit(testing.allocator);
        }
        try testing.expect(due.items.len == 1);
        try testing.expect(due.items[0].id == id);
    }
}

test "FIFO ordering for same due time" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    const id1 = try scheduler.schedule(100, 0);
    const id2 = try scheduler.schedule(100, 0);
    const id3 = try scheduler.schedule(100, 0);

    clock.advance(100);
    var due = try scheduler.pop_due(clock.context().call());
    defer {
        for (due.items) |timer| {
            testing.allocator.destroy(timer);
        }
        due.deinit(testing.allocator);
    }

    try testing.expect(due.items.len == 3);
    try testing.expect(due.items[0].id == id1);
    try testing.expect(due.items[1].id == id2);
    try testing.expect(due.items[2].id == id3);
}

test "cancel prevents execution" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    const id = try scheduler.schedule(100, 0);
    try testing.expect(scheduler.cancel(id));
    try testing.expect(scheduler.count() == 1);

    clock.advance(100);
    var due = try scheduler.pop_due(clock.context().call());
    defer due.deinit(testing.allocator);
    try testing.expect(due.items.len == 0);
    try testing.expect(scheduler.count() == 0);
}

test "interval timer reschedule" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    _ = try scheduler.schedule(100, 50);

    clock.advance(100);
    var due = try scheduler.pop_due(clock.context().call());
    defer due.deinit(testing.allocator);
    try testing.expect(due.items.len == 1);

    const timer = due.items[0];
    try testing.expect(timer.interval_ms == 50);

    try scheduler.reschedule(timer, clock.context().call());
    try testing.expect(scheduler.count() == 1);

    clock.advance(50);
    var due2 = try scheduler.pop_due(clock.context().call());
    defer {
        for (due2.items) |t| {
            testing.allocator.destroy(t);
        }
        due2.deinit(testing.allocator);
    }
    try testing.expect(due2.items.len == 1);
    try testing.expect(due2.items[0].id == timer.id);
}

test "saturating ms to ns conversion" {
    const testing = std.testing;
    const max_ms = std.math.maxInt(u64) / 1_000_000;

    const result1 = ms_to_ns(max_ms);
    try testing.expect(result1 < std.math.maxInt(u64));

    const result2 = ms_to_ns(std.math.maxInt(u64));
    try testing.expect(result2 == std.math.maxInt(u64));
}

test "multiple timers with different delays" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    const id1 = try scheduler.schedule(50, 0);
    const id2 = try scheduler.schedule(100, 0);
    const id3 = try scheduler.schedule(150, 0);

    clock.advance(50);
    var due = try scheduler.pop_due(clock.context().call());
    defer {
        for (due.items) |timer| testing.allocator.destroy(timer);
        due.deinit(testing.allocator);
    }
    try testing.expect(due.items.len == 1);
    try testing.expect(due.items[0].id == id1);

    clock.advance(50);
    var due2 = try scheduler.pop_due(clock.context().call());
    defer {
        for (due2.items) |timer| testing.allocator.destroy(timer);
        due2.deinit(testing.allocator);
    }
    try testing.expect(due2.items.len == 1);
    try testing.expect(due2.items[0].id == id2);

    clock.advance(50);
    var due3 = try scheduler.pop_due(clock.context().call());
    defer {
        for (due3.items) |timer| testing.allocator.destroy(timer);
        due3.deinit(testing.allocator);
    }
    try testing.expect(due3.items.len == 1);
    try testing.expect(due3.items[0].id == id3);
}

test "empty heap pop_due returns empty list" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    var due = try scheduler.pop_due(clock.context().call());
    defer due.deinit(testing.allocator);
    try testing.expect(due.items.len == 0);
}

test "lazy removal of canceled timer" {
    const testing = std.testing;
    var clock = FakeClock{};
    var scheduler = try Scheduler.init(testing.allocator, clock.context());
    defer scheduler.deinit();

    const id = try scheduler.schedule(100, 0);
    try testing.expect(scheduler.count() == 1);

    try testing.expect(scheduler.cancel(id));
    try testing.expect(scheduler.count() == 1);

    clock.advance(100);
    var due = try scheduler.pop_due(clock.context().call());
    defer due.deinit(testing.allocator);
    try testing.expect(due.items.len == 0);
    try testing.expect(scheduler.count() == 0);
}
