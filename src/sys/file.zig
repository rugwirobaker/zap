//! File I/O API implementation for Zap runtime.
//!
//! This module implements a Bun.file-compatible API for JavaScript file operations:
//! - Zap.file(path) - Creates ZapFile objects with lazy loading
//! - Zap.write(destination, data) - Writes data to files asynchronously
//! - ZapFile properties: size, type, name, lastModified
//! - ZapFile methods: text(), arrayBuffer(), bytes(), exists()
//!
//! All file operations use libxev's async I/O with proper Promise integration.
//! Read operations use zero-copy buffer transfer to JavaScript (via ArrayBuffer/TypedArray).
//! Write operations support multiple input types: string, ArrayBuffer, TypedArray, ZapFile.
//!
//! Implementation follows libxev's Completion/Callback model:
//! - Each operation creates a context (FileReadContext/FileWriteContext)
//! - Context holds Promise resolvers, file descriptor, buffer, and xev primitives
//! - Completion callbacks resolve/reject promises and handle cleanup

const std = @import("std");
const bindings = @import("../bindings.zig");
const c = bindings.c;
const Engine = @import("../engine.zig").Engine;
const JSErrorCode = bindings.JSErrorCode;
const xev = @import("xev");
const Runtime = @import("../runtime.zig").Runtime;

/// Handle to a file - private data stored in ZapFile objects.
/// Stores path and runtime reference for lazy file operations.
const FileHandle = struct {
    path: []const u8,
    allocator: std.mem.Allocator,
    runtime: *Runtime,

    /// Cleans up file handle, freeing path memory.
    fn deinit(self: *FileHandle) void {
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
};

/// Get MIME type from file extension
fn get_mime_type(path: []const u8) [:0]const u8 {
    const ext = std.fs.path.extension(path);

    if (std.mem.eql(u8, ext, ".txt")) return "text/plain";
    if (std.mem.eql(u8, ext, ".json")) return "application/json";
    if (std.mem.eql(u8, ext, ".html")) return "text/html";
    if (std.mem.eql(u8, ext, ".htm")) return "text/html";
    if (std.mem.eql(u8, ext, ".css")) return "text/css";
    if (std.mem.eql(u8, ext, ".js")) return "text/javascript";
    if (std.mem.eql(u8, ext, ".xml")) return "application/xml";
    if (std.mem.eql(u8, ext, ".pdf")) return "application/pdf";
    if (std.mem.eql(u8, ext, ".zip")) return "application/zip";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".gif")) return "image/gif";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".mp3")) return "audio/mpeg";
    if (std.mem.eql(u8, ext, ".mp4")) return "video/mp4";

    return "application/octet-stream";
}

/// Context for async file read operations
pub const FileReadContext = struct {
    runtime: *Runtime,
    promise_resolve: c.JSObjectRef,
    promise_reject: c.JSObjectRef,
    path: []u8,
    read_type: enum { text, array_buffer, bytes },
    file_fd: std.posix.fd_t, // File descriptor to close after read
    buffer: []u8, // File contents buffer
    xev_file: xev.File,
    completion: xev.Completion,

    fn get_engine(self: *const FileReadContext) *Engine {
        return self.runtime.engine;
    }

    fn deinit(self: *FileReadContext) void {
        const allocator = self.runtime.allocator;
        allocator.free(self.path);
        allocator.destroy(self);
    }
};

/// Context for async file write operations
pub const FileWriteContext = struct {
    runtime: *Runtime,
    promise_resolve: c.JSObjectRef,
    promise_reject: c.JSObjectRef,
    dest_path: []u8,
    data_buffer: []u8, // Data to write (owned, will be freed)
    file_fd: std.posix.fd_t, // File descriptor to close after write
    xev_file: xev.File,
    completion: xev.Completion,
    bytes_written: usize,

    fn get_engine(self: *const FileWriteContext) *Engine {
        return self.runtime.engine;
    }

    fn deinit(self: *FileWriteContext) void {
        const allocator = self.runtime.allocator;
        allocator.free(self.dest_path);
        allocator.free(self.data_buffer);
        allocator.destroy(self);
    }
};

/// Deallocator callback for ArrayBuffer/TypedArray byte ownership transfer to JSC
fn bytes_deallocator(bytes: ?*anyopaque, deallocator_context: ?*anyopaque) callconv(.c) void {
    _ = deallocator_context;
    if (bytes) |ptr| {
        // JSC gives us a pointer to the buffer we allocated with c_allocator
        // Use std.c.free directly since we don't have size information
        std.c.free(ptr);
    }
}

/// Completion callback for async file write operations
pub fn file_write_complete(
    userdata: ?*FileWriteContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    file: xev.File,
    buffer: xev.WriteBuffer,
    result: xev.WriteError!usize,
) xev.CallbackAction {
    _ = loop;
    _ = comp;
    _ = file;
    _ = buffer;

    const ctx = userdata.?;
    const runtime = ctx.runtime;
    const engine = ctx.get_engine();
    const jsc_ctx = engine.ctx;

    defer {
        // Close file descriptor
        std.posix.close(ctx.file_fd);

        // Unprotect Promise resolve/reject from GC
        c.JSValueUnprotect(jsc_ctx, ctx.promise_resolve);
        c.JSValueUnprotect(jsc_ctx, ctx.promise_reject);
        runtime.protected_count -= 2;

        // Clean up context
        ctx.deinit();
    }

    // Handle write result
    if (result) |bytes_written| {
        // Success - resolve with bytes written count
        const count_value = c.JSValueMakeNumber(jsc_ctx, @floatFromInt(bytes_written));
        _ = engine.resolve_promise(runtime.allocator, ctx.promise_resolve, count_value) catch {};
    } else |_| {
        // Error writing file
        const error_msg = "Failed to write file";
        const js_err = engine.create_error(
            runtime.allocator,
            .@"error",
            error_msg,
        ) catch {
            // Failed to create error, use string fallback
            const s = c.JSStringCreateWithUTF8CString(error_msg);
            defer c.JSStringRelease(s);
            const err_val = c.JSValueMakeString(jsc_ctx, s);
            _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err_val) catch {};
            return .disarm;
        };

        _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, js_err) catch {};
    }

    return .disarm;
}

/// Completion callback for async file read operations
pub fn file_read_complete(
    userdata: ?*FileReadContext,
    loop: *xev.Loop,
    comp: *xev.Completion,
    file: xev.File,
    buffer: xev.ReadBuffer,
    result: xev.ReadError!usize,
) xev.CallbackAction {
    _ = loop;
    _ = comp;
    _ = file;
    _ = buffer;

    const ctx = userdata.?;
    const runtime = ctx.runtime;
    const engine = ctx.get_engine();
    const jsc_ctx = engine.ctx;

    defer {
        // Close file descriptor
        std.posix.close(ctx.file_fd);

        // Unprotect Promise resolve/reject from GC
        c.JSValueUnprotect(jsc_ctx, ctx.promise_resolve);
        c.JSValueUnprotect(jsc_ctx, ctx.promise_reject);
        runtime.protected_count -= 2;

        // Clean up context
        ctx.deinit();
    }

    // Handle read error
    if (result) |bytes_read| {
        // Success - create appropriate JS value based on read_type
        switch (ctx.read_type) {
            .text => {
                // Validate UTF-8
                const data = ctx.buffer[0..bytes_read];
                if (!std.unicode.utf8ValidateSlice(data)) {
                    // Free buffer before rejecting
                    std.heap.c_allocator.free(ctx.buffer);

                    const err = engine.create_error(
                        runtime.allocator,
                        .@"error",
                        "Invalid UTF-8 encoding",
                    ) catch {
                        // Failed to create error, use string fallback
                        const s = c.JSStringCreateWithUTF8CString("Invalid UTF-8 encoding");
                        defer c.JSStringRelease(s);
                        const err_val = c.JSValueMakeString(jsc_ctx, s);
                        _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err_val) catch {};
                        return .disarm;
                    };
                    _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err) catch {};
                    return .disarm;
                }

                // Create JS string (copies the data)
                const s = c.JSStringCreateWithUTF8CString(data.ptr);
                defer c.JSStringRelease(s);
                const str_value = c.JSValueMakeString(jsc_ctx, s);

                // Free buffer after copying to JSString
                std.heap.c_allocator.free(ctx.buffer);

                // Resolve Promise
                _ = engine.resolve_promise(runtime.allocator, ctx.promise_resolve, str_value) catch {};
            },
            .array_buffer => {
                // Create ArrayBuffer with zero-copy transfer
                var exception: c.JSValueRef = null;
                const array_buffer = c.JSObjectMakeArrayBufferWithBytesNoCopy(
                    jsc_ctx,
                    ctx.buffer.ptr,
                    bytes_read,
                    bytes_deallocator,
                    null,
                    &exception,
                );

                if (exception != null or array_buffer == null) {
                    // Failed to create ArrayBuffer - free buffer ourselves
                    std.heap.c_allocator.free(ctx.buffer);
                    const err = engine.create_error(
                        runtime.allocator,
                        .@"error",
                        "Failed to create ArrayBuffer",
                    ) catch {
                        return .disarm;
                    };
                    _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err) catch {};
                    return .disarm;
                }

                // Resolve Promise (buffer ownership transferred to JSC - don't free!)
                _ = engine.resolve_promise(runtime.allocator, ctx.promise_resolve, array_buffer) catch {
                    return .disarm;
                };
            },
            .bytes => {
                // Create Uint8Array with zero-copy transfer
                var exception: c.JSValueRef = null;
                const typed_array = c.JSObjectMakeTypedArrayWithBytesNoCopy(
                    jsc_ctx,
                    c.kJSTypedArrayTypeUint8Array,
                    ctx.buffer.ptr,
                    bytes_read,
                    bytes_deallocator,
                    null,
                    &exception,
                );

                if (exception != null or typed_array == null) {
                    // Failed to create Uint8Array - free buffer ourselves
                    std.heap.c_allocator.free(ctx.buffer);
                    const err = engine.create_error(
                        runtime.allocator,
                        .@"error",
                        "Failed to create Uint8Array",
                    ) catch {
                        return .disarm;
                    };
                    _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err) catch {};
                    return .disarm;
                }

                // Resolve Promise (buffer ownership transferred to JSC - don't free!)
                _ = engine.resolve_promise(runtime.allocator, ctx.promise_resolve, typed_array) catch {
                    return .disarm;
                };
            },
        }
    } else |_| {
        // Free buffer since we're not transferring ownership
        std.heap.c_allocator.free(ctx.buffer);

        // Error reading file - xev.ReadError can be Canceled, ConnectionResetByPeer, EOF, Unexpected
        const error_msg = "Failed to read file";

        const js_err = engine.create_error(
            runtime.allocator,
            .@"error",
            error_msg,
        ) catch {
            // Failed to create error, use string fallback
            const s = c.JSStringCreateWithUTF8CString(error_msg);
            defer c.JSStringRelease(s);
            const err_val = c.JSValueMakeString(jsc_ctx, s);
            _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err_val) catch {};
            return .disarm;
        };

        _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, js_err) catch {};
    }

    return .disarm;
}

/// Property getter: file.size
fn size_getter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }

    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));

    // Open and stat the file
    const file = std.fs.cwd().openFile(data.path, .{}) catch |err| {
        const msg = switch (err) {
            error.FileNotFound => "No such file or directory",
            error.AccessDenied => "Permission denied",
            else => "Failed to open file",
        };
        exception.* = make_error(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    defer file.close();

    const stat = file.stat() catch {
        exception.* = make_error(ctx, "Failed to stat file");
        return c.JSValueMakeUndefined(ctx);
    };

    return c.JSValueMakeNumber(ctx, @floatFromInt(stat.size));
}

/// Property getter: file.type
fn type_getter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    _: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr == null) {
        return c.JSValueMakeUndefined(ctx);
    }

    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    const mime_type = get_mime_type(data.path);

    const s = c.JSStringCreateWithUTF8CString(mime_type);
    defer c.JSStringRelease(s);
    return c.JSValueMakeString(ctx, s);
}

/// Property getter: file.name
fn name_getter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    _: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr == null) {
        return c.JSValueMakeUndefined(ctx);
    }

    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    const basename = std.fs.path.basename(data.path);

    const s = c.JSStringCreateWithUTF8CString(basename.ptr);
    defer c.JSStringRelease(s);
    return c.JSValueMakeString(ctx, s);
}

/// Property getter: file.lastModified
fn lastModified_getter(
    ctx: c.JSContextRef,
    object: c.JSObjectRef,
    _: c.JSStringRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }

    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));

    // Open and stat the file
    const file = std.fs.cwd().openFile(data.path, .{}) catch |err| {
        const msg = switch (err) {
            error.FileNotFound => "No such file or directory",
            error.AccessDenied => "Permission denied",
            else => "Failed to open file",
        };
        exception.* = make_error(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    defer file.close();

    const stat = file.stat() catch {
        exception.* = make_error(ctx, "Failed to stat file");
        return c.JSValueMakeUndefined(ctx);
    };

    // Convert mtime (nanoseconds) to milliseconds
    const mtime_ms: f64 = @floatFromInt(@divFloor(stat.mtime, 1_000_000));
    return c.JSValueMakeNumber(ctx, mtime_ms);
}

/// file.text() - read file as string
fn text_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    return initiate_file_read(ctx, data, .text, exception);
}

/// file.arrayBuffer() - read file as ArrayBuffer
fn array_buffer_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    return initiate_file_read(ctx, data, .array_buffer, exception);
}

/// file.bytes() - read file as Uint8Array
fn bytes_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    return initiate_file_read(ctx, data, .bytes, exception);
}

/// file.exists() - check if file exists (returns Promise<boolean>)
fn exists_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = make_error(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = data.runtime;
    const engine = runtime.engine;

    // Create Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        exception.* = make_error(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    // Check file existence synchronously (stat is fast)
    const exists = blk: {
        const file = std.fs.cwd().openFile(data.path, .{}) catch {
            break :blk false;
        };
        file.close();
        break :blk true;
    };

    // Resolve immediately with boolean result
    const result = c.JSValueMakeBoolean(ctx, exists);
    _ = engine.resolve_promise(runtime.allocator, deferred.resolve, result) catch {
        exception.* = make_error(ctx, "Failed to resolve Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    return deferred.promise;
}

/// Common helper to initiate async file read
fn initiate_file_read(
    ctx: c.JSContextRef,
    data: *FileHandle,
    read_type: @TypeOf(@as(FileReadContext, undefined).read_type),
    exception: [*c]c.JSValueRef,
) c.JSValueRef {
    const runtime = data.runtime;
    const engine = runtime.engine;

    // Open file synchronously (fast syscall)
    const file = std.fs.cwd().openFile(data.path, .{}) catch |err| {
        const msg = switch (err) {
            error.FileNotFound => "No such file or directory",
            error.AccessDenied => "Permission denied",
            else => "Failed to open file",
        };
        exception.* = make_error(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    // DON'T close yet - we need it for async read
    const file_fd = file.handle;

    // Get file size
    const stat = file.stat() catch {
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Failed to stat file");
        return c.JSValueMakeUndefined(ctx);
    };

    // Allocate buffer with C allocator (JSC will free it via our deallocator)
    const buffer = std.heap.c_allocator.alloc(u8, stat.size) catch {
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    // Create Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        std.heap.c_allocator.free(buffer);
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    // Protect Promise resolve/reject
    c.JSValueProtect(ctx, deferred.resolve);
    c.JSValueProtect(ctx, deferred.reject);
    runtime.protected_count += 2;

    // Duplicate path
    const path_copy = runtime.allocator.dupe(u8, data.path) catch {
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;
        std.heap.c_allocator.free(buffer);
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    // Create context
    const read_ctx = runtime.allocator.create(FileReadContext) catch {
        runtime.allocator.free(path_copy);
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;
        std.heap.c_allocator.free(buffer);
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    read_ctx.* = .{
        .runtime = runtime,
        .promise_resolve = deferred.resolve,
        .promise_reject = deferred.reject,
        .path = path_copy,
        .read_type = read_type,
        .file_fd = file_fd,
        .buffer = buffer,
        .xev_file = xev.File.initFd(file_fd),
        .completion = .{},
    };

    // Submit async read via centralized Runtime method
    runtime.submit_file_read(read_ctx);

    return deferred.promise;
}

/// Helper to create an Error object
fn make_error(ctx: c.JSContextRef, message: [:0]const u8) c.JSValueRef {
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

/// Finalize callback for ZapFile objects
fn finalize_file(object: c.JSObjectRef) callconv(.c) void {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr != null) {
        const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
        data.deinit();
    }
}

/// Static properties for ZapFile class
const zap_file_properties = [_]c.JSStaticValue{
    .{
        .name = "size",
        .getProperty = size_getter,
        .setProperty = null,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "type",
        .getProperty = type_getter,
        .setProperty = null,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "name",
        .getProperty = name_getter,
        .setProperty = null,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "lastModified",
        .getProperty = lastModified_getter,
        .setProperty = null,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = null,
        .getProperty = null,
        .setProperty = null,
        .attributes = 0,
    },
};

/// Static functions for ZapFile class
const zap_file_functions = [_]c.JSStaticFunction{
    .{
        .name = "text",
        .callAsFunction = text_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "arrayBuffer",
        .callAsFunction = array_buffer_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "bytes",
        .callAsFunction = bytes_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "exists",
        .callAsFunction = exists_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = null,
        .callAsFunction = null,
        .attributes = 0,
    },
};

/// ZapFile class (initialized once)
var zap_file_class: ?c.JSClassRef = null;

/// Get or create the ZapFile class
fn get_zap_file_class() c.JSClassRef {
    if (zap_file_class) |class| {
        return class;
    }

    var class_def = std.mem.zeroes(c.JSClassDefinition);
    class_def.version = 0;
    class_def.className = "ZapFile";
    class_def.staticValues = &zap_file_properties;
    class_def.staticFunctions = &zap_file_functions;
    class_def.finalize = finalize_file;

    const class = c.JSClassCreate(&class_def);
    zap_file_class = class;
    return class;
}

/// Helper to extract runtime from JSC context via global __zapRuntime__ property
fn get_runtime_from_context(ctx: c.JSContextRef) ?*Runtime {
    const global = c.JSContextGetGlobalObject(ctx);
    const prop_name = c.JSStringCreateWithUTF8CString("__zapRuntime__");
    defer c.JSStringRelease(prop_name);

    var ex: c.JSValueRef = null;
    const value = c.JSObjectGetProperty(ctx, global, prop_name, &ex);
    if (ex != null or value == null) return null;
    if (!c.JSValueIsObject(ctx, value)) return null;

    const obj = c.JSValueToObject(ctx, value, &ex);
    if (ex != null or obj == null) return null;

    const private_data = c.JSObjectGetPrivate(obj);
    if (private_data == null) return null;

    return @ptrCast(@alignCast(private_data));
}

/// Zap.file(path) function
fn zap_file_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argc: usize,
    argv: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argc < 1) {
        exception.* = make_error(ctx, "Zap.file() requires a path argument");
        return c.JSValueMakeUndefined(ctx);
    }

    // Get path argument as string
    var ex: c.JSValueRef = null;
    const s = c.JSValueToStringCopy(ctx, argv[0], &ex);
    if (ex != null or s == null) {
        exception.* = make_error(ctx, "Path must be a string");
        return c.JSValueMakeUndefined(ctx);
    }
    defer c.JSStringRelease(s);

    // Convert to UTF-8
    const max = c.JSStringGetMaximumUTF8CStringSize(s);
    var buf = std.heap.c_allocator.alloc(u8, max) catch {
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    defer std.heap.c_allocator.free(buf);

    const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
    const path_slice = buf[0 .. len - 1]; // exclude null terminator

    // Allocate file handle
    const data = std.heap.c_allocator.create(FileHandle) catch {
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer std.heap.c_allocator.destroy(data);

    const path_copy = std.heap.c_allocator.dupe(u8, path_slice) catch {
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer std.heap.c_allocator.free(path_copy);

    // Get runtime from context
    const runtime = get_runtime_from_context(ctx) orelse {
        exception.* = make_error(ctx, "Runtime not available");
        std.heap.c_allocator.free(path_copy);
        std.heap.c_allocator.destroy(data);
        return c.JSValueMakeUndefined(ctx);
    };

    data.* = .{
        .path = path_copy,
        .allocator = std.heap.c_allocator,
        .runtime = runtime,
    };

    // Create ZapFile object
    const file_class = get_zap_file_class();
    const file_obj = c.JSObjectMake(ctx, file_class, data);

    return file_obj;
}

/// Zap.write(destination, data) function
fn zap_write_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argc: usize,
    argv: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argc < 2) {
        exception.* = make_error(ctx, "Zap.write() requires destination and data arguments");
        return c.JSValueMakeUndefined(ctx);
    }

    // Get runtime from context
    const runtime = get_runtime_from_context(ctx) orelse {
        exception.* = make_error(ctx, "Runtime not available");
        return c.JSValueMakeUndefined(ctx);
    };

    // Parse destination argument (string path or ZapFile)
    const dest_path = blk: {
        // Check if it's a ZapFile object
        if (c.JSValueIsObject(ctx, argv[0])) {
            var ex: c.JSValueRef = null;
            const obj = c.JSValueToObject(ctx, argv[0], &ex);
            if (ex == null and obj != null) {
                const data_ptr = c.JSObjectGetPrivate(obj);
                if (data_ptr != null) {
                    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
                    // Duplicate the path
                    break :blk runtime.allocator.dupe(u8, data.path) catch {
                        exception.* = make_error(ctx, "Out of memory");
                        return c.JSValueMakeUndefined(ctx);
                    };
                }
            }
        }

        // Try as string path
        var ex: c.JSValueRef = null;
        const s = c.JSValueToStringCopy(ctx, argv[0], &ex);
        if (ex != null or s == null) {
            exception.* = make_error(ctx, "Destination must be a string path or ZapFile");
            return c.JSValueMakeUndefined(ctx);
        }
        defer c.JSStringRelease(s);

        const max = c.JSStringGetMaximumUTF8CStringSize(s);
        var buf = std.heap.c_allocator.alloc(u8, max) catch {
            exception.* = make_error(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };
        defer std.heap.c_allocator.free(buf);

        const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
        const path_slice = buf[0 .. len - 1];

        break :blk runtime.allocator.dupe(u8, path_slice) catch {
            exception.* = make_error(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };
    };
    errdefer runtime.allocator.free(dest_path);

    // Parse data argument (string, ArrayBuffer, TypedArray, or ZapFile)
    const data_buffer = blk: {
        // Check if it's a string
        if (c.JSValueIsString(ctx, argv[1])) {
            var ex: c.JSValueRef = null;
            const s = c.JSValueToStringCopy(ctx, argv[1], &ex);
            if (ex != null or s == null) {
                exception.* = make_error(ctx, "Failed to convert string data");
                return c.JSValueMakeUndefined(ctx);
            }
            defer c.JSStringRelease(s);

            const max = c.JSStringGetMaximumUTF8CStringSize(s);
            const buf = runtime.allocator.alloc(u8, max) catch {
                exception.* = make_error(ctx, "Out of memory");
                return c.JSValueMakeUndefined(ctx);
            };

            const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
            const actual_len = len - 1; // exclude null terminator

            // Reallocate to exact size to ensure proper free
            const exact_buf = runtime.allocator.realloc(buf, actual_len) catch {
                runtime.allocator.free(buf);
                exception.* = make_error(ctx, "Out of memory");
                return c.JSValueMakeUndefined(ctx);
            };
            break :blk exact_buf;
        }

        // Check if it's a TypedArray or ArrayBuffer
        if (c.JSValueIsObject(ctx, argv[1])) {
            var ex: c.JSValueRef = null;
            const obj = c.JSValueToObject(ctx, argv[1], &ex);
            if (ex != null or obj == null) {
                exception.* = make_error(ctx, "Invalid data object");
                return c.JSValueMakeUndefined(ctx);
            }

            // Try as TypedArray first
            const typed_array_type = c.JSValueGetTypedArrayType(ctx, obj, &ex);
            if (typed_array_type != c.kJSTypedArrayTypeNone) {
                const byte_ptr = c.JSObjectGetTypedArrayBytesPtr(ctx, obj, &ex);
                if (ex != null or byte_ptr == null) {
                    exception.* = make_error(ctx, "Failed to get TypedArray bytes");
                    return c.JSValueMakeUndefined(ctx);
                }

                const byte_len = c.JSObjectGetTypedArrayByteLength(ctx, obj, &ex);
                if (ex != null) {
                    exception.* = make_error(ctx, "Failed to get TypedArray length");
                    return c.JSValueMakeUndefined(ctx);
                }

                // Copy the data
                const bytes: [*]const u8 = @ptrCast(byte_ptr);
                break :blk runtime.allocator.dupe(u8, bytes[0..byte_len]) catch {
                    exception.* = make_error(ctx, "Out of memory");
                    return c.JSValueMakeUndefined(ctx);
                };
            }

            // Try as ArrayBuffer
            const ab_ptr = c.JSObjectGetArrayBufferBytesPtr(ctx, obj, &ex);
            if (ex == null and ab_ptr != null) {
                const ab_len = c.JSObjectGetArrayBufferByteLength(ctx, obj, &ex);
                if (ex == null) {
                    const bytes: [*]const u8 = @ptrCast(ab_ptr);
                    break :blk runtime.allocator.dupe(u8, bytes[0..ab_len]) catch {
                        exception.* = make_error(ctx, "Out of memory");
                        return c.JSValueMakeUndefined(ctx);
                    };
                }
            }

            // Check if it's a ZapFile - need to read it first
            const data_ptr = c.JSObjectGetPrivate(obj);
            if (data_ptr != null) {
                const file_handle: *FileHandle = @ptrCast(@alignCast(data_ptr));

                // Read the source file synchronously
                const file = std.fs.cwd().openFile(file_handle.path, .{}) catch |err| {
                    const msg = switch (err) {
                        error.FileNotFound => "Source file not found",
                        error.AccessDenied => "Permission denied reading source file",
                        else => "Failed to open source file",
                    };
                    exception.* = make_error(ctx, msg);
                    return c.JSValueMakeUndefined(ctx);
                };
                defer file.close();

                const stat = file.stat() catch {
                    exception.* = make_error(ctx, "Failed to stat source file");
                    return c.JSValueMakeUndefined(ctx);
                };

                const contents = file.readToEndAlloc(runtime.allocator, stat.size) catch {
                    exception.* = make_error(ctx, "Failed to read source file");
                    return c.JSValueMakeUndefined(ctx);
                };

                break :blk contents;
            }
        }

        exception.* = make_error(ctx, "Data must be a string, ArrayBuffer, TypedArray, or ZapFile");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.free(data_buffer);

    // Create Promise
    const engine = runtime.engine;
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        exception.* = make_error(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    // Protect Promise resolve/reject
    c.JSValueProtect(ctx, deferred.resolve);
    c.JSValueProtect(ctx, deferred.reject);
    runtime.protected_count += 2;

    // Open/create destination file
    const dest_file = std.fs.cwd().createFile(dest_path, .{}) catch |err| {
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;

        const msg = switch (err) {
            error.AccessDenied => "Permission denied writing to file",
            error.NoSpaceLeft => "No space left on device",
            else => "Failed to create file",
        };
        exception.* = make_error(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    const file_fd = dest_file.handle;

    // Create write context
    const write_ctx = runtime.allocator.create(FileWriteContext) catch {
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;
        std.posix.close(file_fd);
        exception.* = make_error(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    write_ctx.* = .{
        .runtime = runtime,
        .promise_resolve = deferred.resolve,
        .promise_reject = deferred.reject,
        .dest_path = dest_path,
        .data_buffer = data_buffer,
        .file_fd = file_fd,
        .xev_file = xev.File.initFd(file_fd),
        .completion = .{},
        .bytes_written = 0,
    };

    // Submit async write via centralized Runtime method
    runtime.submit_file_write(write_ctx);

    return deferred.promise;
}

/// Install file I/O methods on the Zap global object
pub fn install_file_io(engine: *Engine, zap_obj: c.JSObjectRef) !void {
    // Add Zap.file function
    const file_fn = engine.create_function("file", zap_file_callback);
    try engine.set_property(zap_obj, "file", file_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

    // Add Zap.write function
    const write_fn = engine.create_function("write", zap_write_callback);
    try engine.set_property(zap_obj, "write", write_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);
}
