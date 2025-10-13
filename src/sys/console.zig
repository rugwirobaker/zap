const std = @import("std");
const c = @import("../bindings.zig").c;
const engine_mod = @import("../engine.zig");
const Engine = engine_mod.Engine;

fn console_log(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argc: usize,
    argv: [*c]const c.JSValueRef,
    _: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const w = &stdout_writer.interface;
    var first = true;
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        if (!first) _ = w.writeAll(" ") catch {};
        first = false;
        if (argv[i] != null) {
            var temp_engine = Engine{ .ctx = @constCast(ctx) };
            if (temp_engine.value_to_utf8(arena.allocator(), argv[i])) |s| {
                _ = w.writeAll(s) catch {};
            } else |_| {
                _ = w.writeAll("[unprintable]") catch {};
            }
        }
    }
    _ = w.writeByte('\n') catch {};
    _ = w.flush() catch {};
    return c.JSValueMakeUndefined(ctx);
}

pub fn register_console(engine: *Engine) !void {
    const console_obj = engine.create_object();
    const log_fn = engine.create_function("log", console_log);
    try engine.set_property(console_obj, "log", log_fn, c.kJSPropertyAttributeReadOnly);
    try engine.set_global_object("console", console_obj);
}
