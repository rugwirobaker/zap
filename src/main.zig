const std = @import("std");
const xev = @import("xev");
const Engine = @import("engine.zig").Engine;
const Runtime = @import("runtime.zig").Runtime;

// Test imports
test {
    _ = @import("timers.zig");
    _ = @import("engine.zig");
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const gpa_allocator = gpa.allocator();
    defer _ = gpa.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa.allocator());
    defer arena.deinit();

    const alloc = arena.allocator();

    var engine = try Engine.init(gpa_allocator);
    defer engine.deinit();

    var runtime = try Runtime.init(gpa_allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const args = try std.process.argsAlloc(alloc);
    defer std.process.argsFree(alloc, args);

    if (args.len >= 3 and std.mem.eql(u8, args[1], "run")) {
        const source = std.fs.cwd().readFileAlloc(alloc, args[2], 1 << 20) catch |err| {
            if (err == error.FileNotFound) {
                std.debug.print("error: File not found: {s}\n", .{args[2]});
                std.process.exit(1);
            }
            return err;
        };
        defer alloc.free(source);
        _ = engine.eval_script(alloc, source, args[2]) catch |err| {
            if (err == error.JSException) {
                std.process.exit(1);
            }
            return err;
        };

        // Run event loop until all timers complete
        runtime.run();

        // Exit with error code if there were unhandled promise rejections
        if (runtime.has_unhandled_rejections()) {
            std.process.exit(1);
        }
    }
}
