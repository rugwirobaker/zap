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
const exception_from = bindings.exception_from;
const Engine = @import("../engine.zig").Engine;
const JSErrorCode = bindings.JSErrorCode;
const xev = @import("xev");
const Runtime = @import("../runtime.zig").Runtime;

/// Handle to a file - private data stored in ZapFile objects.
/// Stores path and runtime reference for lazy file operations.
/// Optionally caches a shared FileSink for persistent write operations.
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

/// Handle to a FileSink - private data stored in FileSink objects.
/// Manages file writes with direct io_uring submission (no buffering).
/// Keeps file descriptor open until .end() is called.
/// Used by both Zap.write() (temporary) and file.writer() (persistent).
const FileSinkHandle = struct {
    path: []const u8, // File path (for lazy opening)
    file_fd: ?std.posix.fd_t, // Lazy - opened on first write
    runtime: *Runtime,
    allocator: std.mem.Allocator,
    ref_count: usize, // For ref()/unref() - keeps process alive if > 0
    closed: bool, // Track if end() was called
    is_temp: bool, // true for Zap.write() temporary sinks
    close_on_write_complete: bool, // For Zap.write() - close after write completes
    pending_operations: usize, // Track pending async writes to prevent closing FD prematurely
    end_promise_resolve: ?c.JSObjectRef, // Promise resolver for end() - called when FD closes
    end_promise_reject: ?c.JSObjectRef, // Promise rejecter for end()

    /// Ensures file descriptor is open, opening it lazily if needed
    fn ensure_open(self: *FileSinkHandle) !void {
        if (self.file_fd == null and !self.closed) {
            const file = try std.fs.cwd().createFile(self.path, .{});
            self.file_fd = file.handle;
        }
    }

    fn deinit(self: *FileSinkHandle) void {
        // Unprotect end() Promise if it exists
        if (self.end_promise_resolve) |resolve| {
            c.JSValueUnprotect(self.runtime.engine.ctx, resolve);
            if (self.end_promise_reject) |reject| {
                c.JSValueUnprotect(self.runtime.engine.ctx, reject);
            }
            self.runtime.protected_count -= 2;
        }

        // Close fd if still open
        if (self.file_fd) |fd| {
            std.posix.close(fd);
        }
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }
};

/// Get MIME type from file extension.
/// Returns appropriate MIME type string for common extensions,
/// defaults to "application/octet-stream" for unknown types.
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

/// Context for async file read operations.
/// Manages Promise resolution, file descriptor, read buffer, and libxev primitives.
/// Buffer ownership is transferred to JavaScript on success (zero-copy via ArrayBuffer/TypedArray).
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

/// Context for async FileSink write operations.
/// Manages Promise resolution, write buffer, and libxev primitives.
/// Data buffer is owned by context and freed after write completes.
pub const FileSinkWriteContext = struct {
    runtime: *Runtime,
    promise_resolve: c.JSObjectRef,
    promise_reject: c.JSObjectRef,
    sink_handle: *FileSinkHandle, // Reference to the FileSink
    data_buffer: []u8, // Data to write (owned, will be freed)
    xev_file: xev.File,
    completion: xev.Completion,
    bytes_written: usize,

    fn get_engine(self: *const FileSinkWriteContext) *Engine {
        return self.runtime.engine;
    }

    fn deinit(self: *FileSinkWriteContext) void {
        const allocator = self.runtime.allocator;
        allocator.free(self.data_buffer);
        allocator.destroy(self);
    }
};

/// Deallocator callback for ArrayBuffer/TypedArray byte ownership transfer to JSC.
/// Called by JavaScriptCore when the ArrayBuffer/TypedArray is garbage collected.
/// Uses std.c.free since buffer was allocated with std.heap.c_allocator.
fn bytes_deallocator(bytes: ?*anyopaque, deallocator_context: ?*anyopaque) callconv(.c) void {
    _ = deallocator_context;
    if (bytes) |ptr| {
        // JSC gives us a pointer to the buffer we allocated with c_allocator
        // Use std.c.free directly since we don't have size information
        std.c.free(ptr);
    }
}

/// Completion callback for FileSink write operations.
/// Invoked by libxev after write completes. Resolves Promise with bytes written.
pub fn file_sink_write_complete(
    userdata: ?*FileSinkWriteContext,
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

    // Decrement pending operations counter
    ctx.sink_handle.pending_operations -= 1;

    defer {
        // Unprotect Promise resolve/reject from GC
        c.JSValueUnprotect(jsc_ctx, ctx.promise_resolve);
        c.JSValueUnprotect(jsc_ctx, ctx.promise_reject);
        runtime.protected_count -= 2;

        // Clean up context
        ctx.deinit();
    }

    // Handle write result
    if (result) |bytes_written| {
        // If this is from Zap.write(), fsync and close after write completes
        if (ctx.sink_handle.close_on_write_complete) {
            if (ctx.sink_handle.file_fd) |fd| {
                // Fsync to ensure durability
                // std.posix.fsync(fd) catch {}; Bun does seem to do this
                // Close the file
                std.posix.close(fd);
                ctx.sink_handle.file_fd = null;
                ctx.sink_handle.closed = true;
            }
        } else if (ctx.sink_handle.closed and ctx.sink_handle.pending_operations == 0) {
            // If end() was called and this is the last pending operation, close now
            if (ctx.sink_handle.file_fd) |fd| {
                std.posix.close(fd);
                ctx.sink_handle.file_fd = null;
            }

            // Resolve the end() Promise if one is waiting
            if (ctx.sink_handle.end_promise_resolve) |resolve| {
                const undef = c.JSValueMakeUndefined(jsc_ctx);
                _ = engine.resolve_promise(runtime.allocator, resolve, undef) catch {};
                c.JSValueUnprotect(jsc_ctx, resolve);
                if (ctx.sink_handle.end_promise_reject) |reject| {
                    c.JSValueUnprotect(jsc_ctx, reject);
                }
                runtime.protected_count -= 2;
                ctx.sink_handle.end_promise_resolve = null;
                ctx.sink_handle.end_promise_reject = null;
            }
        }

        // Success - resolve with bytes written count
        const count_value = c.JSValueMakeNumber(jsc_ctx, @floatFromInt(bytes_written));
        _ = engine.resolve_promise(runtime.allocator, ctx.promise_resolve, count_value) catch {};
    } else |_| {
        // Error writing
        const error_msg = "Failed to write to file";
        const js_err = engine.create_error(
            runtime.allocator,
            .@"error",
            error_msg,
        ) catch {
            const s = c.JSStringCreateWithUTF8CString(error_msg);
            defer c.JSStringRelease(s);
            const err_val = c.JSValueMakeString(jsc_ctx, s);
            _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, err_val) catch {};

            // Reject end() Promise if one is waiting
            if (ctx.sink_handle.end_promise_reject) |reject| {
                _ = engine.reject_promise(runtime.allocator, reject, err_val) catch {};
                c.JSValueUnprotect(jsc_ctx, reject);
                if (ctx.sink_handle.end_promise_resolve) |resolve| {
                    c.JSValueUnprotect(jsc_ctx, resolve);
                }
                runtime.protected_count -= 2;
                ctx.sink_handle.end_promise_resolve = null;
                ctx.sink_handle.end_promise_reject = null;
            }
            return .disarm;
        };

        _ = engine.reject_promise(runtime.allocator, ctx.promise_reject, js_err) catch {};

        // Reject end() Promise if one is waiting
        if (ctx.sink_handle.end_promise_reject) |reject| {
            _ = engine.reject_promise(runtime.allocator, reject, js_err) catch {};
            c.JSValueUnprotect(jsc_ctx, reject);
            if (ctx.sink_handle.end_promise_resolve) |resolve| {
                c.JSValueUnprotect(jsc_ctx, resolve);
            }
            runtime.protected_count -= 2;
            ctx.sink_handle.end_promise_resolve = null;
            ctx.sink_handle.end_promise_reject = null;
        }
    }

    return .disarm;
}

/// Completion callback for async file read operations.
/// Invoked by libxev after read completes. Resolves Promise with appropriate JavaScript value
/// based on read_type (.text = string, .array_buffer = ArrayBuffer, .bytes = Uint8Array).
/// Uses zero-copy buffer transfer for binary data. Handles cleanup and validation.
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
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
        exception.* = exception_from(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    defer file.close();

    const stat = file.stat() catch {
        exception.* = exception_from(ctx, "Failed to stat file");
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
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
        exception.* = exception_from(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    defer file.close();

    const stat = file.stat() catch {
        exception.* = exception_from(ctx, "Failed to stat file");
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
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
        exception.* = exception_from(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = data.runtime;
    const engine = runtime.engine;

    // Create Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        exception.* = exception_from(ctx, "Failed to create Promise");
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
        exception.* = exception_from(ctx, "Failed to resolve Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    return deferred.promise;
}

/// file.writer(options?) - create FileSink for incremental writes
fn writer_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing file data");
        return c.JSValueMakeUndefined(ctx);
    }
    const data: *FileHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = data.runtime;

    // Create FileSinkHandle (don't open file yet - lazy)
    const sink_handle = runtime.allocator.create(FileSinkHandle) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.destroy(sink_handle);

    // Duplicate path for FileSink
    const path_copy = runtime.allocator.dupe(u8, data.path) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.free(path_copy);

    sink_handle.* = .{
        .path = path_copy,
        .file_fd = null, // Lazy - will open on first write
        .runtime = runtime,
        .allocator = runtime.allocator,
        .ref_count = 1, // Start ref'd
        .closed = false,
        .is_temp = false, // Persistent sink
        .close_on_write_complete = false, // User controls lifetime
        .pending_operations = 0,
        .end_promise_resolve = null,
        .end_promise_reject = null,
    };

    // Create FileSink object
    const sink_class = get_file_sink_class();
    const sink_obj = c.JSObjectMake(ctx, sink_class, sink_handle);

    return sink_obj;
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
        exception.* = exception_from(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };
    // DON'T close yet - we need it for async read
    const file_fd = file.handle;

    // Get file size
    const stat = file.stat() catch {
        std.posix.close(file_fd);
        exception.* = exception_from(ctx, "Failed to stat file");
        return c.JSValueMakeUndefined(ctx);
    };

    // Allocate buffer with C allocator (JSC will free it via our deallocator)
    const buffer = std.heap.c_allocator.alloc(u8, stat.size) catch {
        std.posix.close(file_fd);
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    // Create Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        std.heap.c_allocator.free(buffer);
        std.posix.close(file_fd);
        exception.* = exception_from(ctx, "Failed to create Promise");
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
        exception.* = exception_from(ctx, "Out of memory");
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
        exception.* = exception_from(ctx, "Out of memory");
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
        .name = "writer",
        .callAsFunction = writer_callback,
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

/// Finalize callback for FileSink objects
fn finalize_file_sink(object: c.JSObjectRef) callconv(.c) void {
    const data_ptr = c.JSObjectGetPrivate(object);
    if (data_ptr != null) {
        const data: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));
        data.deinit();
    }
}

/// FileSink.write(chunk) - write data directly to io_uring
fn file_sink_write_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    argc: usize,
    argv: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argc < 1) {
        exception.* = exception_from(ctx, "write() requires a data argument");
        return c.JSValueMakeUndefined(ctx);
    }

    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing FileSink data");
        return c.JSValueMakeUndefined(ctx);
    }
    const sink: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = sink.runtime;
    const engine = runtime.engine;

    if (sink.closed) {
        exception.* = exception_from(ctx, "Cannot write to closed FileSink");
        return c.JSValueMakeUndefined(ctx);
    }

    // Parse data argument (string, ArrayBuffer, or TypedArray)
    var data_buffer: []u8 = undefined;

    // Check if it's a string
    if (c.JSValueIsString(ctx, argv[0])) {
        var ex: c.JSValueRef = null;
        const s = c.JSValueToStringCopy(ctx, argv[0], &ex);
        if (ex != null or s == null) {
            exception.* = exception_from(ctx, "Failed to convert string data");
            return c.JSValueMakeUndefined(ctx);
        }
        defer c.JSStringRelease(s);

        const max = c.JSStringGetMaximumUTF8CStringSize(s);
        var buf = runtime.allocator.alloc(u8, max) catch {
            exception.* = exception_from(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };

        const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
        const actual_len = len - 1; // exclude null terminator

        // Allocate owned buffer and copy
        data_buffer = runtime.allocator.alloc(u8, actual_len) catch {
            runtime.allocator.free(buf);
            exception.* = exception_from(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };
        @memcpy(data_buffer, buf[0..actual_len]);
        runtime.allocator.free(buf);
    } else if (c.JSValueIsObject(ctx, argv[0])) {
        // Check if it's a TypedArray or ArrayBuffer
        var ex: c.JSValueRef = null;
        const obj = c.JSValueToObject(ctx, argv[0], &ex);
        if (ex != null or obj == null) {
            exception.* = exception_from(ctx, "Invalid data object");
            return c.JSValueMakeUndefined(ctx);
        }

        // Try as TypedArray first
        const typed_array_type = c.JSValueGetTypedArrayType(ctx, obj, &ex);
        if (typed_array_type != c.kJSTypedArrayTypeNone) {
            const byte_ptr = c.JSObjectGetTypedArrayBytesPtr(ctx, obj, &ex);
            if (ex != null or byte_ptr == null) {
                exception.* = exception_from(ctx, "Failed to get TypedArray bytes");
                return c.JSValueMakeUndefined(ctx);
            }

            const byte_len = c.JSObjectGetTypedArrayByteLength(ctx, obj, &ex);
            if (ex != null) {
                exception.* = exception_from(ctx, "Failed to get TypedArray length");
                return c.JSValueMakeUndefined(ctx);
            }

            const bytes: [*]const u8 = @ptrCast(byte_ptr);

            // Allocate owned buffer and copy
            data_buffer = runtime.allocator.alloc(u8, byte_len) catch {
                exception.* = exception_from(ctx, "Out of memory");
                return c.JSValueMakeUndefined(ctx);
            };
            @memcpy(data_buffer, bytes[0..byte_len]);
        } else {
            // Try as ArrayBuffer
            const ab_ptr = c.JSObjectGetArrayBufferBytesPtr(ctx, obj, &ex);
            if (ex == null and ab_ptr != null) {
                const ab_len = c.JSObjectGetArrayBufferByteLength(ctx, obj, &ex);
                if (ex == null) {
                    const bytes: [*]const u8 = @ptrCast(ab_ptr);

                    // Allocate owned buffer and copy
                    data_buffer = runtime.allocator.alloc(u8, ab_len) catch {
                        exception.* = exception_from(ctx, "Out of memory");
                        return c.JSValueMakeUndefined(ctx);
                    };
                    @memcpy(data_buffer, bytes[0..ab_len]);
                } else {
                    exception.* = exception_from(ctx, "Data must be a string, ArrayBuffer, or TypedArray");
                    return c.JSValueMakeUndefined(ctx);
                }
            } else {
                exception.* = exception_from(ctx, "Data must be a string, ArrayBuffer, or TypedArray");
                return c.JSValueMakeUndefined(ctx);
            }
        }
    } else {
        exception.* = exception_from(ctx, "Data must be a string, ArrayBuffer, or TypedArray");
        return c.JSValueMakeUndefined(ctx);
    }

    // Create Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        runtime.allocator.free(data_buffer);
        exception.* = exception_from(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    // Protect Promise resolve/reject from GC
    c.JSValueProtect(ctx, deferred.resolve);
    c.JSValueProtect(ctx, deferred.reject);
    runtime.protected_count += 2;

    // Ensure file is open
    sink.ensure_open() catch |err| {
        runtime.allocator.free(data_buffer);
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;
        const msg = switch (err) {
            error.AccessDenied => "Permission denied",
            error.NoSpaceLeft => "No space left on device",
            else => "Failed to open file",
        };
        exception.* = exception_from(ctx, msg);
        return c.JSValueMakeUndefined(ctx);
    };

    // Create write context
    const write_ctx = runtime.allocator.create(FileSinkWriteContext) catch {
        runtime.allocator.free(data_buffer);
        c.JSValueUnprotect(ctx, deferred.resolve);
        c.JSValueUnprotect(ctx, deferred.reject);
        runtime.protected_count -= 2;
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };

    write_ctx.* = FileSinkWriteContext{
        .runtime = runtime,
        .promise_resolve = deferred.resolve,
        .promise_reject = deferred.reject,
        .sink_handle = sink,
        .data_buffer = data_buffer,
        .xev_file = xev.File{ .fd = sink.file_fd.? },
        .completion = xev.Completion{},
        .bytes_written = 0,
    };

    // Track pending operation
    sink.pending_operations += 1;

    // Submit to io_uring
    runtime.submit_file_sink_write(write_ctx);

    return deferred.promise;
}

/// FileSink.flush() - fsync file to disk
fn file_sink_flush_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing FileSink data");
        return c.JSValueMakeUndefined(ctx);
    }
    const sink: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = sink.runtime;
    const engine = runtime.engine;

    if (sink.closed) {
        exception.* = exception_from(ctx, "Cannot flush closed FileSink");
        return c.JSValueMakeUndefined(ctx);
    }

    // If file hasn't been opened yet (no writes), resolve immediately
    if (sink.file_fd == null) {
        const deferred = engine.create_deferred_promise(runtime.allocator) catch {
            exception.* = exception_from(ctx, "Failed to create Promise");
            return c.JSValueMakeUndefined(ctx);
        };

        const undef = c.JSValueMakeUndefined(ctx);
        _ = engine.resolve_promise(runtime.allocator, deferred.resolve, undef) catch {
            exception.* = exception_from(ctx, "Failed to resolve Promise");
            return c.JSValueMakeUndefined(ctx);
        };

        return deferred.promise;
    }

    // Call fsync synchronously (libxev doesn't support fsync)
    std.posix.fsync(sink.file_fd.?) catch {
        exception.* = exception_from(ctx, "Failed to sync file to disk");
        return c.JSValueMakeUndefined(ctx);
    };

    // Create and immediately resolve Promise
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        exception.* = exception_from(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    const undef = c.JSValueMakeUndefined(ctx);
    _ = engine.resolve_promise(runtime.allocator, deferred.resolve, undef) catch {
        exception.* = exception_from(ctx, "Failed to resolve Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    return deferred.promise;
}

/// FileSink.end() - fsync and close file
fn file_sink_end_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing FileSink data");
        return c.JSValueMakeUndefined(ctx);
    }
    const sink: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));
    const runtime = sink.runtime;
    const engine = runtime.engine;

    if (sink.closed) {
        exception.* = exception_from(ctx, "FileSink already closed");
        return c.JSValueMakeUndefined(ctx);
    }

    // Mark as closed immediately to prevent new writes
    sink.closed = true;

    // Create Promise that will resolve when FD is actually closed
    const deferred = engine.create_deferred_promise(runtime.allocator) catch {
        exception.* = exception_from(ctx, "Failed to create Promise");
        return c.JSValueMakeUndefined(ctx);
    };

    // If file hasn't been opened yet (no writes), resolve immediately
    if (sink.file_fd == null) {
        const undef = c.JSValueMakeUndefined(ctx);
        _ = engine.resolve_promise(runtime.allocator, deferred.resolve, undef) catch {
            exception.* = exception_from(ctx, "Failed to resolve Promise");
            return c.JSValueMakeUndefined(ctx);
        };
        return deferred.promise;
    }

    // Call fsync synchronously (libxev doesn't support fsync)
    std.posix.fsync(sink.file_fd.?) catch {
        exception.* = exception_from(ctx, "Failed to sync file to disk");
        return c.JSValueMakeUndefined(ctx);
    };

    // If no pending operations, close immediately and resolve
    if (sink.pending_operations == 0) {
        std.posix.close(sink.file_fd.?);
        sink.file_fd = null;

        const undef = c.JSValueMakeUndefined(ctx);
        _ = engine.resolve_promise(runtime.allocator, deferred.resolve, undef) catch {
            exception.* = exception_from(ctx, "Failed to resolve Promise");
            return c.JSValueMakeUndefined(ctx);
        };
    } else {
        // Pending operations exist - defer resolution until last write completes
        sink.end_promise_resolve = deferred.resolve;
        sink.end_promise_reject = deferred.reject;
        c.JSValueProtect(ctx, deferred.resolve);
        c.JSValueProtect(ctx, deferred.reject);
        runtime.protected_count += 2;
    }

    return deferred.promise;
}

/// FileSink.ref() - keep process alive
fn file_sink_ref_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing FileSink data");
        return c.JSValueMakeUndefined(ctx);
    }
    const sink: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));

    sink.ref_count += 1;

    return c.JSValueMakeUndefined(ctx);
}

/// FileSink.unref() - allow process to exit
fn file_sink_unref_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    this_object: c.JSObjectRef,
    _: usize,
    _: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    const data_ptr = c.JSObjectGetPrivate(this_object);
    if (data_ptr == null) {
        exception.* = exception_from(ctx, "Internal error: missing FileSink data");
        return c.JSValueMakeUndefined(ctx);
    }
    const sink: *FileSinkHandle = @ptrCast(@alignCast(data_ptr));

    if (sink.ref_count > 0) {
        sink.ref_count -= 1;
    }

    return c.JSValueMakeUndefined(ctx);
}

/// Static functions for FileSink class
const file_sink_functions = [_]c.JSStaticFunction{
    .{
        .name = "write",
        .callAsFunction = file_sink_write_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "flush",
        .callAsFunction = file_sink_flush_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "end",
        .callAsFunction = file_sink_end_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "ref",
        .callAsFunction = file_sink_ref_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = "unref",
        .callAsFunction = file_sink_unref_callback,
        .attributes = c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete,
    },
    .{
        .name = null,
        .callAsFunction = null,
        .attributes = 0,
    },
};

/// FileSink class (initialized once)
var file_sink_class: ?c.JSClassRef = null;

/// Get or create the FileSink class
fn get_file_sink_class() c.JSClassRef {
    if (file_sink_class) |class| {
        return class;
    }

    var class_def = std.mem.zeroes(c.JSClassDefinition);
    class_def.version = 0;
    class_def.className = "FileSink";
    class_def.staticFunctions = &file_sink_functions;
    class_def.finalize = finalize_file_sink;

    const class = c.JSClassCreate(&class_def);
    file_sink_class = class;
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
        exception.* = exception_from(ctx, "Zap.file() requires a path argument");
        return c.JSValueMakeUndefined(ctx);
    }

    // Get path argument as string
    var ex: c.JSValueRef = null;
    const s = c.JSValueToStringCopy(ctx, argv[0], &ex);
    if (ex != null or s == null) {
        exception.* = exception_from(ctx, "Path must be a string");
        return c.JSValueMakeUndefined(ctx);
    }
    defer c.JSStringRelease(s);

    // Convert to UTF-8
    const max = c.JSStringGetMaximumUTF8CStringSize(s);
    var buf = std.heap.c_allocator.alloc(u8, max) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    defer std.heap.c_allocator.free(buf);

    const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
    const path_slice = buf[0 .. len - 1]; // exclude null terminator

    // Allocate file handle
    const data = std.heap.c_allocator.create(FileHandle) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer std.heap.c_allocator.destroy(data);

    const path_copy = std.heap.c_allocator.dupe(u8, path_slice) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer std.heap.c_allocator.free(path_copy);

    // Get runtime from context
    const runtime = get_runtime_from_context(ctx) orelse {
        exception.* = exception_from(ctx, "Runtime not available");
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
/// Creates a temporary FileSink, writes data, and calls end() (one-shot write)
fn zap_write_callback(
    ctx: c.JSContextRef,
    _: c.JSObjectRef,
    _: c.JSObjectRef,
    argc: usize,
    argv: [*c]const c.JSValueRef,
    exception: [*c]c.JSValueRef,
) callconv(.c) c.JSValueRef {
    if (argc < 2) {
        exception.* = exception_from(ctx, "Zap.write() requires destination and data arguments");
        return c.JSValueMakeUndefined(ctx);
    }

    // Get runtime from context
    const runtime = get_runtime_from_context(ctx) orelse {
        exception.* = exception_from(ctx, "Runtime not available");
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
                        exception.* = exception_from(ctx, "Out of memory");
                        return c.JSValueMakeUndefined(ctx);
                    };
                }
            }
        }

        // Try as string path
        var ex: c.JSValueRef = null;
        const s = c.JSValueToStringCopy(ctx, argv[0], &ex);
        if (ex != null or s == null) {
            exception.* = exception_from(ctx, "Destination must be a string path or ZapFile");
            return c.JSValueMakeUndefined(ctx);
        }
        defer c.JSStringRelease(s);

        const max = c.JSStringGetMaximumUTF8CStringSize(s);
        var buf = std.heap.c_allocator.alloc(u8, max) catch {
            exception.* = exception_from(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };
        defer std.heap.c_allocator.free(buf);

        const len = c.JSStringGetUTF8CString(s, buf.ptr, max);
        const path_slice = buf[0 .. len - 1];

        break :blk runtime.allocator.dupe(u8, path_slice) catch {
            exception.* = exception_from(ctx, "Out of memory");
            return c.JSValueMakeUndefined(ctx);
        };
    };
    errdefer runtime.allocator.free(dest_path);

    // Create temporary FileSink
    const sink_handle = runtime.allocator.create(FileSinkHandle) catch {
        exception.* = exception_from(ctx, "Out of memory");
        return c.JSValueMakeUndefined(ctx);
    };
    errdefer runtime.allocator.destroy(sink_handle);

    sink_handle.* = .{
        .path = dest_path,
        .file_fd = null, // Lazy - will open on first write
        .runtime = runtime,
        .allocator = runtime.allocator,
        .ref_count = 1,
        .closed = false,
        .is_temp = true, // Temporary sink for one-shot write
        .close_on_write_complete = true, // Auto-close after write completes
        .pending_operations = 0,
        .end_promise_resolve = null,
        .end_promise_reject = null,
    };

    // Create FileSink JSObject (temporary, will be GC'd after write completes)
    const sink_class = get_file_sink_class();
    const sink_obj = c.JSObjectMake(ctx, sink_class, sink_handle);

    // Call sink.write(data) which will auto-close after completion
    const write_args = [_]c.JSValueRef{argv[1]};
    return file_sink_write_callback(ctx, sink_obj, sink_obj, 1, &write_args, exception);
}

/// Install file I/O methods on the Zap global object.
/// Registers Zap.file() and Zap.write() functions.
/// Must be called during runtime initialization before executing user scripts.
pub fn install_file_io(engine: *Engine, zap_obj: c.JSObjectRef) !void {
    // Add Zap.file function
    const file_fn = engine.create_function("file", zap_file_callback);
    try engine.set_property(zap_obj, "file", file_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);

    // Add Zap.write function
    const write_fn = engine.create_function("write", zap_write_callback);
    try engine.set_property(zap_obj, "write", write_fn, c.kJSPropertyAttributeReadOnly | c.kJSPropertyAttributeDontDelete);
}

// === Tests ===

test "Zap.write() single file" {
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    var runtime = try Runtime.init(std.testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\Zap.write("/tmp/zap-test-single.txt", "Hello World")
        \\    .then(() => { console.log("WRITE_OK"); })
        \\    .catch((err) => { console.log("WRITE_ERROR:", err); });
    ;

    std.debug.print("\n[TEST] About to eval script\n", .{});
    _ = try engine.eval_script(std.testing.allocator, script, "test");
    std.debug.print("[TEST] Script evaluated, about to run event loop\n", .{});
    std.debug.print("[TEST] Protected count: {d}\n", .{runtime.protected_count});

    runtime.run();

    std.debug.print("[TEST] Event loop finished\n", .{});
    std.debug.print("[TEST] Protected count after: {d}\n", .{runtime.protected_count});

    // Verify file was created
    const file = try std.fs.cwd().openFile("/tmp/zap-test-single.txt", .{});
    defer file.close();

    const content = try file.readToEndAlloc(std.testing.allocator, 1024);
    defer std.testing.allocator.free(content);

    try std.testing.expectEqualStrings("Hello World", content);
}

test "Zap.file().text() read" {
    // Create test file
    const test_content = "Test content for reading";
    {
        const file = try std.fs.cwd().createFile("/tmp/zap-test-read.txt", .{});
        defer file.close();
        try file.writeAll(test_content);
    }

    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    var runtime = try Runtime.init(std.testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\Zap.file("/tmp/zap-test-read.txt").text()
        \\    .then((content) => { console.log("READ:", content); })
        \\    .catch((err) => { console.log("READ_ERROR:", err); });
    ;

    _ = try engine.eval_script(std.testing.allocator, script, "test");
    runtime.run();
}

test "Zap.write() multiple files sequentially" {
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    var runtime = try Runtime.init(std.testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\let count = 0;
        \\function writeNext(i) {
        \\    if (i >= 10) {
        \\        console.log("ALL_DONE");
        \\        return;
        \\    }
        \\    Zap.write("/tmp/zap-test-multi-" + i + ".txt", "File " + i)
        \\        .then(() => {
        \\            count++;
        \\            writeNext(i + 1);
        \\        })
        \\        .catch((err) => { console.log("ERROR:", err); });
        \\}
        \\writeNext(0);
    ;

    _ = try engine.eval_script(std.testing.allocator, script, "test");
    runtime.run();

    // Verify files were created
    for (0..10) |i| {
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/tmp/zap-test-multi-{d}.txt", .{i});

        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();

        const content = try file.readToEndAlloc(std.testing.allocator, 1024);
        defer std.testing.allocator.free(content);

        const expected = try std.fmt.allocPrint(std.testing.allocator, "File {d}", .{i});
        defer std.testing.allocator.free(expected);

        try std.testing.expectEqualStrings(expected, content);
    }
}

test "Zap.write() with async function" {
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    var runtime = try Runtime.init(std.testing.allocator, &engine);
    defer runtime.deinit();

    try runtime.install_globals();

    const script =
        \\async function writeFiles() {
        \\    console.log("START");
        \\    for (let i = 0; i < 5; i++) {
        \\        console.log("WRITE", i);
        \\        await Zap.write("/tmp/zap-test-async-" + i + ".txt", "Async " + i);
        \\    }
        \\    console.log("DONE");
        \\}
        \\writeFiles().catch((err) => { console.log("ERROR:", err); });
    ;

    _ = try engine.eval_script(std.testing.allocator, script, "test");
    runtime.run();

    // Verify files were created
    for (0..5) |i| {
        var buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "/tmp/zap-test-async-{d}.txt", .{i});

        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();

        const content = try file.readToEndAlloc(std.testing.allocator, 1024);
        defer std.testing.allocator.free(content);

        const expected = try std.fmt.allocPrint(std.testing.allocator, "Async {d}", .{i});
        defer std.testing.allocator.free(expected);

        try std.testing.expectEqualStrings(expected, content);
    }
}
