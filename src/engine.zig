const std = @import("std");
const c = @import("bindings.zig").c;

fn js_string_to_utf8_alloc(alloc: std.mem.Allocator, s: c.JSStringRef) ![]u8 {
    const max = c.JSStringGetMaximumUTF8CStringSize(s);
    const buf = try alloc.alloc(u8, max);
    const written = c.JSStringGetUTF8CString(s, buf.ptr, max);
    return buf[0 .. written - 1];
}

fn value_to_utf8_alloc(alloc: std.mem.Allocator, ctx: c.JSContextRef, v: c.JSValueRef) ![]u8 {
    var ex: c.JSValueRef = null;
    const str = c.JSValueToStringCopy(ctx, v, &ex);
    if (ex != null or str == null) return error.JSException;
    defer c.JSStringRelease(str);
    return js_string_to_utf8_alloc(alloc, str);
}

pub const Engine = struct {
    ctx: c.JSGlobalContextRef,

    pub fn init() Engine {
        return .{ .ctx = c.JSGlobalContextCreate(null) };
    }

    pub fn deinit(self: *Engine) void {
        c.JSGlobalContextRelease(self.ctx);
    }

    pub fn value_to_utf8(self: *Engine, alloc: std.mem.Allocator, v: c.JSValueRef) ![]u8 {
        return value_to_utf8_alloc(alloc, self.ctx, v);
    }

    pub fn format_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) ![]u8 {
        return value_to_utf8_alloc(alloc, self.ctx, ex);
    }

    pub fn eval_script(self: *Engine, alloc: std.mem.Allocator, code: []const u8, label: []const u8) !void {
        var ex: c.JSValueRef = null;

        const code_c = try alloc.dupeZ(u8, code);
        defer alloc.free(code_c);
        const label_c = try alloc.dupeZ(u8, label);
        defer alloc.free(label_c);

        const s_code = c.JSStringCreateWithUTF8CString(code_c.ptr);
        defer c.JSStringRelease(s_code);
        const s_label = c.JSStringCreateWithUTF8CString(label_c.ptr);
        defer c.JSStringRelease(s_label);

        const global = c.JSContextGetGlobalObject(self.ctx);
        const result = c.JSEvaluateScript(self.ctx, s_code, global, s_label, 1, &ex);
        if (ex != null) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            if (self.format_exception(arena.allocator(), ex)) |s| {
                var stderr_buffer: [4096]u8 = undefined;
                var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
                _ = stderr_writer.interface.print("JSC exception: {s}\n", .{s}) catch {};
                _ = stderr_writer.interface.flush() catch {};
            } else |_| {}
            return error.JSException;
        }
        if (result != null) {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const s = self.value_to_utf8(arena.allocator(), result) catch "undefined";
            var stdout_buffer: [4096]u8 = undefined;
            var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
            try stdout_writer.interface.print("{s}\n", .{s});
            try stdout_writer.interface.flush();
        }
    }

    pub fn create_object(self: *Engine) c.JSObjectRef {
        return c.JSObjectMake(self.ctx, null, null);
    }

    pub fn create_function(self: *Engine, name: [:0]const u8, cb: c.JSObjectCallAsFunctionCallback) c.JSObjectRef {
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        return c.JSObjectMakeFunctionWithCallback(self.ctx, s_name, cb);
    }

    pub fn set_property(self: *Engine, obj: c.JSObjectRef, name: [:0]const u8, value: c.JSValueRef, attrs: c.JSPropertyAttributes) !void {
        var ex: c.JSValueRef = null;
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        c.JSObjectSetProperty(self.ctx, obj, s_name, value, attrs, &ex);
        if (ex != null) return error.JSException;
    }

    pub fn set_global_object(self: *Engine, name: [:0]const u8, obj: c.JSObjectRef) !void {
        var ex: c.JSValueRef = null;
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        const global = c.JSContextGetGlobalObject(self.ctx);
        c.JSObjectSetProperty(self.ctx, global, s_name, obj, c.kJSPropertyAttributeNone, &ex);
        if (ex != null) return error.JSException;
    }
};
