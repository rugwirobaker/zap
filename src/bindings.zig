const std = @import("std");

pub const c = @cImport({
    @cInclude("JavaScriptCore/JavaScript.h");
    @cInclude("JavaScriptCore/JSTypedArray.h");
});

pub const JSErrorCode = enum(u8) {
    @"error",
    reference_error,
    type_error,
    range_error,
    syntax_error,
    uri_error,
    eval_error,
    aggregate_error,
};

pub const JSErrorInfo = struct {
    code: JSErrorCode,
    name: []const u8,
    message: []const u8,
    stack: ?[]const u8,
    source_url: ?[]const u8,
    line: ?u32,
    column: ?u32,
};

/// Lookup table mapping JavaScript error names to JSErrorCode enum values.
pub const error_name_map = [_]struct { name: []const u8, code: JSErrorCode }{
    .{ .name = "ReferenceError", .code = .reference_error },
    .{ .name = "TypeError", .code = .type_error },
    .{ .name = "RangeError", .code = .range_error },
    .{ .name = "SyntaxError", .code = .syntax_error },
    .{ .name = "URIError", .code = .uri_error },
    .{ .name = "EvalError", .code = .eval_error },
    .{ .name = "AggregateError", .code = .aggregate_error },
};

/// Map a JavaScript error name (e.g., "TypeError") to its JSErrorCode enum value.
/// Returns: JSErrorCode enum value, or .@"error" if the name is not recognized.
pub fn js_err_code_from_name(name: []const u8) JSErrorCode {
    for (error_name_map) |e| {
        if (std.mem.eql(u8, name, e.name)) return e.code;
    }
    return .@"error";
}

/// Map a JSErrorCode enum value to its JavaScript error name.
/// Returns: zero-terminated error name string (e.g., "TypeError").
pub fn js_err_name_from_code(code: JSErrorCode) [:0]const u8 {
    return switch (code) {
        .reference_error => "ReferenceError",
        .type_error => "TypeError",
        .range_error => "RangeError",
        .syntax_error => "SyntaxError",
        .uri_error => "URIError",
        .eval_error => "EvalError",
        .aggregate_error => "AggregateError",
        .@"error" => "Error",
    };
}

/// Convert a JSValueRef to u64, or null if not a valid positive number.
pub fn js_value_to_u64(ctx: c.JSContextRef, value: c.JSValueRef) ?u64 {
    if (!c.JSValueIsNumber(ctx, value)) return null;

    var ex: c.JSValueRef = null;
    const n = c.JSValueToNumber(ctx, value, &ex);
    if (ex != null or n < 0) return null;

    return @intFromFloat(n);
}

/// Set a JSC exception with a UTF-8 message.
pub fn set_exception(ctx: c.JSContextRef, exception: [*c]c.JSValueRef, message: [:0]const u8) void {
    const msg_str = c.JSStringCreateWithUTF8CString(message);
    defer c.JSStringRelease(msg_str);
    exception.* = c.JSValueMakeString(ctx, msg_str);
}

/// Create exception/error object from message
pub fn exception_from(ctx: c.JSContextRef, message: [:0]const u8) c.JSValueRef {
    const s = c.JSStringCreateWithUTF8CString(message);
    defer c.JSStringRelease(s);
    const msg_value = c.JSValueMakeString(ctx, s);

    const args = [_]c.JSValueRef{msg_value};
    var ex: c.JSValueRef = null;
    const err = c.JSObjectMakeError(ctx, 1, &args, &ex);
    if (ex != null or err == null) {
        return msg_value; // Fallback to string
    }
    return err;
}
