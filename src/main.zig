const std = @import("std");
const xev = @import("xev");
const Engine = @import("engine.zig").Engine;
const Runtime = @import("runtime.zig").Runtime;
const console_sys = @import("sys/console.zig");

// Test imports
test {
    _ = @import("scheduler.zig");
    _ = @import("runtime.zig");
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const gpa_allocator = gpa.allocator();
    defer _ = gpa.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    const alloc = arena.allocator();

    var engine = Engine.init();
    defer engine.deinit();

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var runtime = try Runtime.init(gpa_allocator, &loop, &engine);
    defer runtime.deinit();

    try console_sys.register_console(&engine);
    try runtime.install_globals();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    if (args.len >= 3 and std.mem.eql(u8, args[1], "run")) {
        const source = try std.fs.cwd().readFileAlloc(alloc, args[2], 1 << 20);
        defer alloc.free(source);
        _ = engine.eval_script(alloc, source, args[2]) catch |err| {
            if (err == error.JSException) {
                std.process.exit(1);
            }
            return err;
        };

        // Run event loop until all timers complete
        runtime.run();
    }
}
