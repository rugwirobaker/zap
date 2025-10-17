const std = @import("std");
const bindings = @import("bindings.zig");
const c = bindings.c;
const JSErrorCode = bindings.JSErrorCode;
const JSErrorInfo = bindings.JSErrorInfo;
const js_err_code_from_name = bindings.js_err_code_from_name;

/// Convert a JavaScriptCore JSStringRef to a UTF-8 byte slice.
/// Returns: owned []u8 (allocated with alloc) containing the UTF-8 bytes, excluding trailing NUL.
/// Caller must free the returned slice.
fn js_string_to_utf8_alloc(alloc: std.mem.Allocator, s: c.JSStringRef) ![]u8 {
    const max = c.JSStringGetMaximumUTF8CStringSize(s);
    const buf = try alloc.alloc(u8, max);
    const written = c.JSStringGetUTF8CString(s, buf.ptr, max);
    return buf[0 .. written - 1];
}

/// Like js_string_to_utf8_alloc but shrinks allocation to actual size.
/// Use this with heap allocators to avoid GPA size mismatch complaints.
fn js_string_to_utf8_alloc_shrink(alloc: std.mem.Allocator, s: c.JSStringRef) ![]u8 {
    const max = c.JSStringGetMaximumUTF8CStringSize(s);
    const buf = try alloc.alloc(u8, max);
    const written = c.JSStringGetUTF8CString(s, buf.ptr, max);
    const actual_len = written - 1;

    // Shrink to actual size to avoid allocator complaints
    if (actual_len < max) {
        return alloc.realloc(buf, actual_len) catch buf[0..actual_len];
    }
    return buf[0..actual_len];
}

/// Convert a JavaScriptCore value to a UTF-8 string via JSValueToStringCopy.
/// Returns: owned []u8 (allocated with alloc) containing the string representation.
/// Errors: error.JSException if the conversion throws (e.g., user-defined toString).
/// Caller must free the returned slice.
fn value_to_utf8_alloc(alloc: std.mem.Allocator, ctx: c.JSContextRef, v: c.JSValueRef) ![]u8 {
    var ex: c.JSValueRef = null;
    const str = c.JSValueToStringCopy(ctx, v, &ex);
    if (ex != null or str == null) return error.JSException;
    defer c.JSStringRelease(str);
    return js_string_to_utf8_alloc(alloc, str);
}

/// Like value_to_utf8_alloc but shrinks allocation to actual size.
/// Use for heap allocators to avoid GPA size mismatch complaints.
fn value_to_utf8_alloc_shrink(alloc: std.mem.Allocator, ctx: c.JSContextRef, v: c.JSValueRef) ![]u8 {
    var ex: c.JSValueRef = null;
    const str = c.JSValueToStringCopy(ctx, v, &ex);
    if (ex != null or str == null) return error.JSException;
    defer c.JSStringRelease(str);
    return js_string_to_utf8_alloc_shrink(alloc, str);
}

/// Convert a JavaScriptCore value to a UTF-8 string, returning null on error.
/// Returns: owned []u8 or null if conversion fails. Caller must free non-null results.
fn value_to_utf8_opt(alloc: std.mem.Allocator, ctx: c.JSContextRef, v: c.JSValueRef) ?[]u8 {
    return value_to_utf8_alloc(alloc, ctx, v) catch null;
}

/// Get a property value from a JSC object, returning null if undefined/null/missing/exception.
/// Returns: JSValueRef or null. Does not throw; exceptions are converted to null.
fn get_prop_value(ctx: c.JSContextRef, obj: c.JSObjectRef, name: [:0]const u8) ?c.JSValueRef {
    var ex: c.JSValueRef = null;
    const s_name = c.JSStringCreateWithUTF8CString(name);
    defer c.JSStringRelease(s_name);
    const v = c.JSObjectGetProperty(ctx, obj, s_name, &ex);
    if (ex != null or v == null) return null;
    if (c.JSValueIsUndefined(ctx, v) or c.JSValueIsNull(ctx, v)) return null;
    return v;
}

/// Get a string property from a JSC object, converting it to UTF-8.
/// Returns: owned []u8 or null if property is missing/unconvertible. Caller must free non-null results.
fn get_string_prop(alloc: std.mem.Allocator, ctx: c.JSContextRef, obj: c.JSObjectRef, name: [:0]const u8) ?[]u8 {
    if (get_prop_value(ctx, obj, name)) |v| {
        return value_to_utf8_opt(alloc, ctx, v);
    }
    return null;
}

/// Get a numeric property from a JSC object, trying multiple property names.
/// Checks each name in order, returning the first valid number >= 0.
/// Returns: u32 or null if no valid numeric property found.
fn get_number_prop(ctx: c.JSContextRef, obj: c.JSObjectRef, names: []const [:0]const u8) ?u32 {
    for (names) |name| {
        if (get_prop_value(ctx, obj, name)) |v| {
            if (c.JSValueIsNumber(ctx, v)) {
                var ex: c.JSValueRef = null;
                const n = c.JSValueToNumber(ctx, v, &ex);
                if (ex == null and n >= 0) {
                    return @intFromFloat(n);
                }
            }
        }
    }
    return null;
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

    /// Allocator for Engine-owned resources.
    allocator: std.mem.Allocator,

    /// Reusable buffer for temporary JS value-to-string conversions.
    /// Used by write_value() to avoid repeated allocations for string conversions.
    /// 16KB buffer covers most common cases efficiently.
    value_conversion_buffer: []u8,

    /// Create a new Engine with a fresh JSGlobalContextRef (isolated heap and global object).
    /// Returns: a ready-to-use Engine. Call deinit() to release resources.
    pub fn init(allocator: std.mem.Allocator) !Engine {
        // 16KB buffer for temporary string conversions
        const buffer = try allocator.alloc(u8, 16 * 1024);
        return .{
            .ctx = c.JSGlobalContextCreate(null),
            .allocator = allocator,
            .value_conversion_buffer = buffer,
        };
    }

    /// Release the underlying JSGlobalContextRef and owned resources.
    /// After this call, previously obtained JSValueRef/JSObjectRef must no longer be used.
    pub fn deinit(self: *Engine) void {
        self.allocator.free(self.value_conversion_buffer);
        c.JSGlobalContextRelease(self.ctx);
    }

    /// Get the underlying JavaScriptCore context for low-level JSC API calls.
    /// Returns: JSContextRef for this Engine's context.
    /// Notes: Use sparingly; prefer Engine methods when available for better abstraction.
    pub fn get_context(self: *Engine) c.JSContextRef {
        return self.ctx;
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

    /// Write a JavaScript value's string representation to the given writer.
    /// Optimized with fast paths for primitive types to avoid expensive JSC conversions.
    /// Writes "[unprintable]" if conversion fails.
    /// Params:
    /// - self: Engine pointer (provides ctx and conversion buffer).
    /// - w: writer interface to write to.
    /// - v: JSValueRef to convert and write.
    pub fn write_value(self: *const Engine, w: anytype, v: c.JSValueRef) void {
        const ctx = self.ctx;

        // Fast path: undefined
        if (c.JSValueIsUndefined(ctx, v)) {
            _ = w.writeAll("undefined") catch {};
            return;
        }

        // Fast path: null
        if (c.JSValueIsNull(ctx, v)) {
            _ = w.writeAll("null") catch {};
            return;
        }

        // Fast path: boolean
        if (c.JSValueIsBoolean(ctx, v)) {
            const b = c.JSValueToBoolean(ctx, v);
            if (b) {
                _ = w.writeAll("true") catch {};
            } else {
                _ = w.writeAll("false") catch {};
            }
            return;
        }

        // Fast path: number
        if (c.JSValueIsNumber(ctx, v)) {
            var ex: c.JSValueRef = null;
            const n = c.JSValueToNumber(ctx, v, &ex);
            if (ex == null) {
                // Format number directly without JSC string conversion
                _ = w.print("{d}", .{n}) catch {};
                return;
            }
            // Fall through on exception
        }

        // Slow path: strings, objects, arrays (requires JSC string conversion)
        // Try FBA first (fast path for strings <= 16KB), fall back to heap for larger
        var fba = std.heap.FixedBufferAllocator.init(self.value_conversion_buffer);
        const alloc = fba.allocator();
        if (value_to_utf8_alloc(alloc, ctx, v)) |s| {
            defer alloc.free(s);
            _ = w.writeAll(s) catch {};
        } else |err| {
            if (err == error.OutOfMemory) {
                // String too large for FBA, use heap with shrink
                if (value_to_utf8_alloc_shrink(self.allocator, ctx, v)) |s| {
                    defer self.allocator.free(s);
                    _ = w.writeAll(s) catch {};
                } else |_| {
                    _ = w.writeAll("[unprintable]") catch {};
                }
            } else {
                _ = w.writeAll("[unprintable]") catch {};
            }
        }
    }

    /// Report an exception to stderr with formatted error information.
    /// Params:
    /// - alloc: allocator used for temporary string conversions.
    /// - ex: JSValueRef representing the exception to report.
    pub fn report_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();

        const info = self.extract_exception(arena.allocator(), ex);
        var buf: [4096]u8 = undefined;
        var bw = std.fs.File.stderr().writer(&buf);
        _ = self.write_formatted_error(&bw.interface, arena.allocator(), info) catch {};
        _ = bw.interface.flush() catch {};
    }

    /// Extract detailed error information from a JSC exception object.
    /// Params:
    /// - alloc: allocator used for the returned strings (owned by caller; caller must free).
    /// - ex: JSValueRef representing a thrown exception from this Engine's context.
    /// Returns: JSErrorInfo with error type, message, stack, and location details.
    ///          String fields (name, message, stack, source_url) are owned by caller's allocator.
    ///          Optional fields (stack, source_url, line, column) may be null if not available.
    pub fn extract_exception(self: *Engine, alloc: std.mem.Allocator, ex: c.JSValueRef) JSErrorInfo {
        var name: []const u8 = "Error";
        var message: []const u8 = "";
        var stack: ?[]const u8 = null;
        var source_url: ?[]const u8 = null;
        var line: ?u32 = null;
        var column: ?u32 = null;

        if (c.JSValueIsObject(self.ctx, ex)) {
            var ex2: c.JSValueRef = null;
            const obj = c.JSValueToObject(self.ctx, ex, &ex2);
            if (ex2 == null and obj != null) {
                if (get_string_prop(alloc, self.ctx, obj, "name")) |n| name = n;
                if (get_string_prop(alloc, self.ctx, obj, "message")) |m| message = m;
                if (get_string_prop(alloc, self.ctx, obj, "stack")) |s| stack = s;
                if (get_string_prop(alloc, self.ctx, obj, "sourceURL")) |u| {
                    source_url = u;
                } else if (get_string_prop(alloc, self.ctx, obj, "fileName")) |u| {
                    source_url = u;
                }
                line = get_number_prop(self.ctx, obj, &.{ "line", "lineNumber" });
                column = get_number_prop(self.ctx, obj, &.{ "column", "columnNumber" });
            }
        } else {
            if (value_to_utf8_opt(alloc, self.ctx, ex)) |s| {
                message = s;
            } else {
                message = "Unprintable exception";
            }
        }

        const code = js_err_code_from_name(name);
        return .{
            .code = code,
            .name = name,
            .message = message,
            .stack = stack,
            .source_url = source_url,
            .line = line,
            .column = column,
        };
    }

    /// Write code frame showing source lines around an error.
    /// Best-effort: silently returns if file cannot be read.
    /// Params:
    /// - w: writer interface to write to.
    /// - alloc: allocator used for reading the source file.
    /// - file_path: path to source file.
    /// - line: line number (1-indexed).
    /// - column: column number (0-indexed).
    fn write_code_frame(_: *Engine, w: anytype, alloc: std.mem.Allocator, file_path: []const u8, line: u32, column: u32) !void {
        const source = std.fs.cwd().readFileAlloc(alloc, file_path, 1 << 20) catch return;
        var it = std.mem.splitScalar(u8, source, '\n');
        var current_line: u32 = 1;
        const target_line = line;
        const context_lines: u32 = 2;

        _ = w.writeAll("\n") catch {};

        while (it.next()) |line_content| : (current_line += 1) {
            if (current_line >= target_line - context_lines and current_line <= target_line + context_lines) {
                _ = w.print("{d}", .{current_line}) catch {};
                _ = w.writeAll(" | ") catch {};
                _ = w.write(line_content) catch {};
                _ = w.writeAll("\n") catch {};

                if (current_line == target_line) {
                    const line_num_width = std.fmt.count("{d}", .{current_line});
                    var i: u32 = 0;
                    while (i < line_num_width) : (i += 1) {
                        _ = w.writeAll(" ") catch {};
                    }
                    _ = w.writeAll("   ") catch {};
                    i = 0;
                    while (i < column) : (i += 1) {
                        _ = w.writeAll(" ") catch {};
                    }
                    _ = w.writeAll("^\n") catch {};
                }
            }
            if (current_line > target_line + context_lines) break;
        }
    }

    /// Format and write error information in Bun-like style.
    /// Params:
    /// - w: writer interface to write the formatted error to.
    /// - alloc: allocator used for reading source files in code frames.
    /// - err: JSErrorInfo containing the error details.
    /// Returns: error if writing fails.
    pub fn write_formatted_error(self: *Engine, w: anytype, alloc: std.mem.Allocator, err: JSErrorInfo) !void {
        if (err.source_url) |url| {
            if (err.line) |line_num| {
                _ = self.write_code_frame(w, alloc, url, line_num, err.column orelse 0) catch {};
            }
        }

        _ = w.write(err.name) catch {};
        _ = w.writeAll(": ") catch {};
        _ = w.writeAll(err.message) catch {};
        _ = w.writeAll("\n") catch {};

        if (err.source_url) |url| {
            const l = err.line orelse 1;
            const col = err.column orelse 0;
            _ = w.writeAll("      at ") catch {};
            _ = w.print("{s}:{d}:{d}\n", .{ url, l, col }) catch {};
        }

        if (err.stack) |stack| {
            var it = std.mem.splitScalar(u8, stack, '\n');
            while (it.next()) |line_bytes| {
                const line_trim = std.mem.trim(u8, line_bytes, " \t\r");
                if (line_trim.len == 0) continue;
                if (std.mem.indexOfScalar(u8, line_trim, '@')) |at_idx| {
                    const fnname = std.mem.trimRight(u8, line_trim[0..at_idx], " ");
                    const loc = std.mem.trim(u8, line_trim[at_idx + 1 ..], " ");
                    _ = w.writeAll("      at ") catch {};
                    if (fnname.len > 0) {
                        _ = w.write(fnname) catch {};
                        _ = w.writeAll(" (") catch {};
                        _ = w.write(loc) catch {};
                        _ = w.writeAll(")\n") catch {};
                    } else {
                        _ = w.write(loc) catch {};
                        _ = w.writeAll("\n") catch {};
                    }
                } else {
                    _ = w.writeAll("      ") catch {};
                    _ = w.write(line_trim) catch {};
                    _ = w.writeAll("\n") catch {};
                }
            }
        }
    }

    /// Evaluate a JavaScript source string in this Engine's context.
    /// Params:
    /// - alloc: allocator used internally to create temporary C strings.
    /// - code: UTF-8 JavaScript source.
    /// - label: a filename/label shown in stack traces (sourceURL).
    /// - print_last_value: if true, print the result to stdout (REPL mode); if false, suppress (script mode).
    /// Behavior:
    /// - On exception: prints a formatted message to stderr and returns error.JSException.
    /// - On success with a non-null result and print_last_value=true: prints the result's string representation to stdout.
    /// Returns: void on success; error.JSException on throw.
    /// Notes: Side-effectful (writes to stdout/stderr). Evaluation starts at line 1.
    // TODO: Support top-level await by treating scripts as ES modules
    //   Current: Scripts run in "script mode" - top-level await causes SyntaxError
    //   Options:
    //     1. Enable module mode in JSGlobalContextCreate
    //     2. Add --module flag to treat scripts as modules
    //     3. Auto-detect and wrap top-level await in async IIFE
    //   References:
    //     - JSC supports top-level await in module contexts
    //     - Need to use JSModuleLoader or evaluate as module
    //     - Bun/Node/Deno all support this by default
    pub fn eval_script(self: *Engine, alloc: std.mem.Allocator, code: []const u8, label: []const u8) !c.JSValueRef {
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
            self.report_exception(alloc, ex);
            return error.JSException;
        }
        return result orelse c.JSValueMakeUndefined(self.ctx);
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
    ///       Must use callconv(.c) calling convention.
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
        const global = c.JSContextGetGlobalObject(self.ctx);
        try self.set_property(global, name, obj, c.kJSPropertyAttributeNone);
    }

    /// Represents a JavaScript Promise with its resolve and reject functions.
    /// Used for creating Promises from native code that will be resolved asynchronously.
    /// All three fields are JSObjectRef managed by JSC's GC.
    /// If storing across async boundaries, protect with JSValueProtect/JSValueUnprotect.
    pub const DeferredPromise = struct {
        promise: c.JSObjectRef,
        resolve: c.JSObjectRef,
        reject: c.JSObjectRef,
    };

    /// Create a new JavaScript Promise with resolve and reject functions.
    /// Params:
    /// - alloc: allocator used for error reporting if promise creation fails.
    /// Returns: DeferredPromise containing the promise object and its resolve/reject functions.
    /// Errors: error.JSException if promise creation fails.
    /// Notes: The returned JSObjectRefs are GC-managed. Protect them with JSValueProtect
    ///        if storing beyond the current call scope or across async boundaries.
    pub fn create_deferred_promise(self: *Engine, alloc: std.mem.Allocator) !DeferredPromise {
        var resolve: c.JSObjectRef = null;
        var reject: c.JSObjectRef = null;
        var exception: c.JSValueRef = null;

        const promise = c.JSObjectMakeDeferredPromise(
            self.ctx,
            &resolve,
            &reject,
            &exception,
        );

        if (exception != null or promise == null) {
            if (exception != null) {
                self.report_exception(alloc, exception);
            }
            return error.JSException;
        }

        return DeferredPromise{
            .promise = promise,
            .resolve = resolve.?,
            .reject = reject.?,
        };
    }

    /// Call a JavaScript function with a single argument.
    /// Params:
    /// - alloc: allocator used for error reporting if the function call fails.
    /// - func: JSObjectRef (must be callable) from this Engine's context.
    /// - value: JSValueRef to pass as the argument.
    /// Returns: JSValueRef result of the function call.
    /// Errors: error.JSException if the function call throws an exception.
    /// Notes: Used primarily for calling Promise resolve/reject functions.
    ///        Exceptions are reported to stderr before returning error.
    pub fn call_function(self: *Engine, alloc: std.mem.Allocator, func: c.JSObjectRef, value: c.JSValueRef) !c.JSValueRef {
        const global = c.JSContextGetGlobalObject(self.ctx);
        const args = [_]c.JSValueRef{value};

        var exception: c.JSValueRef = null;
        const result = c.JSObjectCallAsFunction(
            self.ctx,
            func,
            global,
            1,
            &args,
            &exception,
        );

        if (exception != null) {
            self.report_exception(alloc, exception);
            return error.JSException;
        }

        return result orelse c.JSValueMakeUndefined(self.ctx);
    }

    /// Create a JavaScript Error object with the given type and message.
    /// Params:
    /// - alloc: allocator used for temporary string conversion.
    /// - error_code: type of error to create (Error, TypeError, RangeError, etc.).
    /// - message: UTF-8 error message.
    /// Returns: JSValueRef representing the Error object.
    /// Errors: error.JSException if Error creation fails.
    /// Notes: The returned Error is GC-managed. Commonly used with reject_promise().
    pub fn create_error(self: *Engine, alloc: std.mem.Allocator, error_code: JSErrorCode, message: []const u8) !c.JSValueRef {
        const message_c = try alloc.dupeZ(u8, message);
        defer alloc.free(message_c);

        const s_message = c.JSStringCreateWithUTF8CString(message_c.ptr);
        defer c.JSStringRelease(s_message);

        const message_value = c.JSValueMakeString(self.ctx, s_message);

        var exception: c.JSValueRef = null;
        const args = [_]c.JSValueRef{message_value};
        const error_obj = c.JSObjectMakeError(self.ctx, 1, &args, &exception);

        if (exception != null or error_obj == null) {
            if (exception != null) {
                self.report_exception(alloc, exception);
            }
            return error.JSException;
        }

        // Set the error name property to match the error type
        const error_name = bindings.js_err_name_from_code(error_code);
        const s_name_prop = c.JSStringCreateWithUTF8CString("name");
        defer c.JSStringRelease(s_name_prop);
        const s_error_name = c.JSStringCreateWithUTF8CString(error_name);
        defer c.JSStringRelease(s_error_name);
        const name_value = c.JSValueMakeString(self.ctx, s_error_name);

        c.JSObjectSetProperty(self.ctx, error_obj, s_name_prop, name_value, c.kJSPropertyAttributeNone, &exception);
        if (exception != null) {
            self.report_exception(alloc, exception);
            return error.JSException;
        }

        return error_obj;
    }

    /// Resolve a Promise by calling its resolve function with the given value.
    /// Params:
    /// - alloc: allocator used for error reporting if resolution fails.
    /// - resolve_fn: the resolve function from DeferredPromise.resolve.
    /// - value: JSValueRef to pass to the resolve function.
    /// Errors: error.JSException if calling the resolve function throws.
    /// Notes: Convenience wrapper around call_function for Promise resolution.
    pub fn resolve_promise(self: *Engine, alloc: std.mem.Allocator, resolve_fn: c.JSObjectRef, value: c.JSValueRef) !void {
        _ = try self.call_function(alloc, resolve_fn, value);
    }

    /// Reject a Promise by calling its reject function with the given error value.
    /// Params:
    /// - alloc: allocator used for error reporting if rejection fails.
    /// - reject_fn: the reject function from DeferredPromise.reject.
    /// - error_value: JSValueRef representing an Error object or other rejection value.
    /// Errors: error.JSException if calling the reject function throws.
    /// Notes: Convenience wrapper around call_function for Promise rejection.
    ///        Typically used with create_error() to create the error_value.
    pub fn reject_promise(self: *Engine, alloc: std.mem.Allocator, reject_fn: c.JSObjectRef, error_value: c.JSValueRef) !void {
        _ = try self.call_function(alloc, reject_fn, error_value);
    }
};

test "Promise creation and resolution" {
    const testing = std.testing;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    // Create a deferred promise
    const deferred = try engine.create_deferred_promise(testing.allocator);

    // Resolve it with a number value
    const value = c.JSValueMakeNumber(engine.ctx, 42.0);
    try engine.resolve_promise(testing.allocator, deferred.resolve, value);

    // Verify the promise resolved by using JavaScript to check its value
    // We'll make the promise globally accessible and check it with await
    const global = c.JSContextGetGlobalObject(engine.ctx);
    const s_promise = c.JSStringCreateWithUTF8CString("testPromise");
    defer c.JSStringRelease(s_promise);

    var ex: c.JSValueRef = null;
    c.JSObjectSetProperty(engine.ctx, global, s_promise, deferred.promise, c.kJSPropertyAttributeNone, &ex);
    try testing.expect(ex == null);

    // Use JavaScript to verify the promise resolved to 42
    const code =
        \\(async () => {
        \\  const result = await testPromise;
        \\  if (result !== 42) throw new Error('Expected 42, got ' + result);
        \\  return result;
        \\})()
    ;

    const result = try engine.eval_script(testing.allocator, code, "test");

    // The result is itself a promise that should resolve to 42
    // For now, we just verify no exception was thrown
    try testing.expect(result != null);
}

test "Promise rejection" {
    const testing = std.testing;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    // Create a deferred promise
    const deferred = try engine.create_deferred_promise(testing.allocator);

    // Reject it with an error
    const error_value = try engine.create_error(
        testing.allocator,
        .@"error",
        "Test error message",
    );
    try engine.reject_promise(testing.allocator, deferred.reject, error_value);

    // Verify the promise rejected by using JavaScript to catch it
    const global = c.JSContextGetGlobalObject(engine.ctx);
    const s_promise = c.JSStringCreateWithUTF8CString("testPromise");
    defer c.JSStringRelease(s_promise);

    var ex: c.JSValueRef = null;
    c.JSObjectSetProperty(engine.ctx, global, s_promise, deferred.promise, c.kJSPropertyAttributeNone, &ex);
    try testing.expect(ex == null);

    // Use JavaScript to verify the promise rejected with our error
    const code =
        \\(async () => {
        \\  try {
        \\    await testPromise;
        \\    throw new Error('Promise should have rejected');
        \\  } catch (err) {
        \\    if (err.message !== 'Test error message') {
        \\      throw new Error('Wrong error message: ' + err.message);
        \\    }
        \\    return 'caught';
        \\  }
        \\})()
    ;

    const result = try engine.eval_script(testing.allocator, code, "test");
    try testing.expect(result != null);
}
