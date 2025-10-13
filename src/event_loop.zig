const std = @import("std");
const Engine = @import("engine.zig").Engine;

pub const EventLoop = struct {
    pub fn init(_: std.mem.Allocator) EventLoop {
        return .{};
    }

    pub fn deinit(_: *EventLoop) void {}

    pub fn run(_: *EventLoop, _: *Engine) !void {
        return;
    }
};
