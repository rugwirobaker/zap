const std = @import("std");
const Engine = @import("engine.zig").Engine;
const EventLoop = @import("event_loop.zig").EventLoop;
const console_sys = @import("sys/console.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    const alloc = arena.allocator();

    var engine = Engine.init();
    defer engine.deinit();

    try console_sys.register_console(&engine);

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    if (args.len >= 3 and std.mem.eql(u8, args[1], "run")) {
        const source = try std.fs.cwd().readFileAlloc(alloc, args[2], 1 << 20);
        defer alloc.free(source);
        engine.eval_script(alloc, source, args[2], false) catch |err| {
            if (err == error.JSException) {
                std.process.exit(1);
            }
            return err;
        };
    }
}
