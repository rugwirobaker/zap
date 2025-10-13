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

/// Engine wraps a JavaScriptCore global execution context and provides helpers
/// to evaluate scripts, expose host objects/functions, and convert values.
///
/// Type glossary (JavaScriptCore):
/// - JSGlobalContextRef: A global execution context with its own global object and heap.
///   Must be released with JSGlobalContextRelease. Values/objects belong to a specific context.
/// - JSContextRef: Base context type used by many JSC APIs; compatible with JSGlobalContextRef.
/// - JSValueRef: Opaque handle to any JavaScript value (number, string, object, etc.).
/// - JSObjectRef: A JSValueRef that is an object/function. GC-managed by JSC.
/// - JSStringRef: JSC string type (not a Zig slice). Create/convert via JSStringCreate*/JSStringGetUTF8CString; release with JSStringRelease.
/// - JSObjectCallAsFunctionCallback: C callback invoked when a native function is called from JS.
/// - JSPropertyAttributes: Bitmask controlling property flags (writable, enumerable, configurable).
///
/// Notes:
/// - Use values/objects only with the Engine's context. If you store JSValueRef/JSObjectRef beyond
///   a call, protect/unprotect with JSValueProtect/JSValueUnprotect to manage GC reachability.
/// - JavaScriptCore contexts are not thread-safe; use an Engine on the thread that created it.
pub const Engine = struct {
    /// Underlying JavaScriptCore global execution context for this Engine.
    /// All JSValueRef/JSObjectRef used with this Engine must belong to this context.
    /// Lifetime: valid from init() to deinit(). Not thread-safe; use on the creating thread.
    ctx: c.JSGlobalContextRef,

    /// Create a new Engine with a fresh JSGlobalContextRef (isolated heap and global object).
    /// Returns: a ready-to-use Engine. Call deinit() to release resources.
    pub fn init() Engine {
        return .{ .ctx = c.JSGlobalContextCreate(null) };
    }

    /// Release the underlying JSGlobalContextRef.
    /// After this call, previously obtained JSValueRef/JSObjectRef must no longer be used.
    pub fn deinit(self: *Engine) void {
        c.JSGlobalContextRelease(self.ctx);
    }

    /// Convert a JavaScript value to a UTF-8 string using JSValueToStringCopy.
    /// Params:
    /// - alloc: allocator used for the returned bytes; caller must free.
    /// - v: JSValueRef (opaque handle to any JS value) belonging to this Engine's context.
    /// Returns: owned []u8 containing the string representation (no trailing NUL).
    /// Errors: error.JSException if JSValueToStringCopy throws (e.g., user-defined toString errors).
    pub fn value_to_utf8(self: *Engine, alloc: std.mem.Allocator, v: c.JSValueRef) ![]u8 {
        return value_to_utf8_alloc(alloc, self.ctx, v);
    }

    /// Convert an exception value to a UTF-8 string (helper for formatting errors).
    /// Params:
    /// - alloc: allocator used for the returned bytes; caller must free.
    /// - ex: JSValueRef representing a thrown exception from this Engine's context.
    /// Returns: owned []u8 with the exception's message/description.
    /// Errors: error.JSException if conversion throws.
    pub fn format_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) ![]u8 {
        return value_to_utf8_alloc(alloc, self.ctx, ex);
    }

    /// Evaluate a JavaScript source string in this Engine's context.
    /// Params:
    /// - alloc: allocator used internally to create temporary C strings.
    /// - code: UTF-8 JavaScript source.
    /// - label: a filename/label shown in stack traces (sourceURL).
    /// Behavior:
    /// - On exception: prints a formatted message to stderr and returns error.JSException.
    /// - On success with a non-null result: prints the result's string representation to stdout.
    /// Returns: void on success; error.JSException on throw.
    /// Notes: Side-effectful (writes to stdout/stderr). Evaluation starts at line 1.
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

    /// Create a new empty object in this Engine's context.
    /// Returns: JSObjectRef managed by JSC's GC. Protect with JSValueProtect if storing globally.
    pub fn create_object(self: *Engine) c.JSObjectRef {
        return c.JSObjectMake(self.ctx, null, null);
    }

    /// Create a native function object with the given name and callback.
    /// Params:
    /// - name: zero-terminated UTF-8 function name (used in stack traces/debuggers).
    /// - cb: JSObjectCallAsFunctionCallback invoked when JS calls this function.
    /// Returns: JSObjectRef for the function, in this Engine's context.
    /// Notes: Install it on an object/global via set_property or set_global_object.
    ///        Protect with JSValueProtect if you retain it across calls.
    pub fn create_function(self: *Engine, name: [:0]const u8, cb: c.JSObjectCallAsFunctionCallback) c.JSObjectRef {
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        return c.JSObjectMakeFunctionWithCallback(self.ctx, s_name, cb);
    }

    /// Define or update a property on a given object.
    /// Params:
    /// - obj: JSObjectRef (target object) from this Engine's context.
    /// - name: zero-terminated UTF-8 property name.
    /// - value: JSValueRef to assign (must belong to this context).
    /// - attrs: JSPropertyAttributes bitmask (e.g., kJSPropertyAttributeNone).
    /// Errors: error.JSException if the property set triggers an exception (e.g., setter throws).
    pub fn set_property(self: *Engine, obj: c.JSObjectRef, name: [:0]const u8, value: c.JSValueRef, attrs: c.JSPropertyAttributes) !void {
        var ex: c.JSValueRef = null;
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        c.JSObjectSetProperty(self.ctx, obj, s_name, value, attrs, &ex);
        if (ex != null) return error.JSException;
    }

    /// Set a property on the global object (globalThis) in this Engine's context.
    /// Params:
    /// - name: zero-terminated UTF-8 property name.
    /// - obj: JSObjectRef (value to assign) from this context.
    /// Errors: error.JSException if the assignment triggers an exception.
    /// Notes: Equivalent to set_property(global, name, obj, kJSPropertyAttributeNone).
    pub fn set_global_object(self: *Engine, name: [:0]const u8, obj: c.JSObjectRef) !void {
        var ex: c.JSValueRef = null;
        const s_name = c.JSStringCreateWithUTF8CString(name);
        defer c.JSStringRelease(s_name);
        const global = c.JSContextGetGlobalObject(self.ctx);
        c.JSObjectSetProperty(self.ctx, global, s_name, obj, c.kJSPropertyAttributeNone, &ex);
        if (ex != null) return error.JSException;
    }
};
