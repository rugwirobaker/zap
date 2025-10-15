# plan-012-file-io.md

## Overview

Implement file I/O API inspired by Bun's `Bun.file()` API. This is a multi-phase project that requires:
1. Promise infrastructure (JSC integration)
2. Global Zap object
3. libxev threadpool configuration
4. Async file operations returning Promises

## Target API (from Bun)

```js
// Create file reference (lazy)
const foo = Zap.file("foo.txt"); // relative to cwd

// Synchronous properties
foo.size;          // number of bytes
foo.type;          // MIME type
foo.name;          // filename
foo.lastModified;  // timestamp

// Async reading methods (return Promises)
await foo.text();        // contents as string
await foo.arrayBuffer(); // contents as ArrayBuffer
await foo.bytes();       // contents as Uint8Array

// Future (defer):
await foo.json();        // parse as JSON
await foo.stream();      // ReadableStream
await foo.exists();      // check if exists
await Zap.write(dest, data); // write file
```

## Missing Primitives

1. **Zap global object**: Runtime-level object exposed to JS (like `Bun` or `Deno`)
2. **Promise support**: Need JSC APIs to create Promises and resolve/reject them from native code
3. **ArrayBuffer/TypedArray**: JSC APIs to create these from native buffers
4. **libxev File operations**: Already available via `xev.File` watcher
5. **Threadpool**: libxev provides threadpool for blocking file operations
6. **MIME detection**: Logic to determine file type (start with extension mapping)

## libxev File API Research

### File Watcher (`src/watcher/file.zig`)

**Initialization:**
```zig
const file = xev.File.init(std_fs_file);      // From std.fs.File
const file = xev.File.initFd(fd);             // From file descriptor
```

**Operations:**
- `read(loop, completion, buffer, UserData, userdata, callback)` - read entire file
- `pread(loop, completion, buffer, offset, UserData, userdata, callback)` - read at offset
- `write(loop, completion, buffer, UserData, userdata, callback)` - write
- `pwrite(loop, completion, buffer, offset, UserData, userdata, callback)` - write at offset
- `close(loop, completion, UserData, userdata, callback)` - close file
- `poll(...)` - check readiness

**Threading Model:**
- File operations use libxev's threadpool (blocking operations offloaded)
- Completion callback fires when operation completes
- Callback runs on event loop thread

**Completion Pattern:**
```zig
fn callback(
    userdata: ?*UserData,
    loop: *xev.Loop,
    c: *xev.Completion,
    result: ReadError!usize  // or WriteError!usize, etc.
) xev.CallbackAction {
    // Handle result
    // Return .disarm or .rearm
}
```

### Threadpool (`src/ThreadPool.zig`)

**Initialization:**
```zig
var pool: xev.ThreadPool = undefined;
try pool.init(.{});  // default config
defer pool.deinit();
```

**Configuration:**
- Lock-free, allocation-free (except thread spawning)
- Dynamically spawns threads
- Tasks must be pointer-stable until completion

**Integration with Loop:**
- Loop configuration can specify threadpool
- Backend operations use threadpool automatically for blocking I/O

**Lifecycle:**
- `init()` - create pool
- `shutdown()` - signal threads to finish
- `deinit()` - wait for threads and cleanup

### libxev Architecture (from docs)

**Key Concepts:**
1. **Proactor model**: Notifies on completion, not just readiness
2. **Zero allocations**: All memory managed by user
3. **Completions**: Represent single async operation, must have stable memory
4. **Callbacks**: Compile-time known, always inlined

**Loop Run Modes:**
- `.no_wait` - process ready completions, don't block
- `.once` - wait for at least one completion
- `.until_done` - run until all completions finished

## JavaScriptCore Promise APIs (to research)

Need to find these JSC APIs:
- `JSObjectMakeDeferredPromise()` - create Promise and get resolve/reject functions
- How to call resolve/reject from native code
- How to protect Promise-related JSObjectRefs from GC
- Error handling with Promise rejection

## Implementation Phases

### Phase 1: Promise Infrastructure (plan-012a)

**Goal:** Enable creating and resolving Promises from native code

**Tasks:**
1. Research JSC Promise APIs:
   - How to create a deferred Promise
   - How to get resolve/reject functions
   - Proper GC protection for Promise references

2. Add to `engine.zig`:
   ```zig
   pub const DeferredPromise = struct {
       promise: c.JSObjectRef,
       resolve: c.JSObjectRef,
       reject: c.JSObjectRef,
   };

   pub fn create_deferred_promise(self: *Engine) !DeferredPromise;
   pub fn resolve_promise(self: *Engine, resolve_fn: c.JSObjectRef, value: c.JSValueRef) !void;
   pub fn reject_promise(self: *Engine, reject_fn: c.JSObjectRef, error_value: c.JSValueRef) !void;
   ```

3. Build completion bridge pattern:
   - Store resolve/reject functions with userdata
   - Protect them from GC until completion fires
   - Call appropriate function from libxev callback
   - Unprotect after resolution

4. Write tests:
   - Create Promise from native, resolve with value
   - Create Promise from native, reject with error
   - Verify GC protection works

**Deliverable:** Engine can create and control Promises from Zig code

---

### Phase 2: Zap Global Object & File Metadata (plan-012b)

**Goal:** Expose `Zap.file(path)` that returns file object with metadata properties

**Tasks:**
1. Create Zap global object:
   - New `src/sys/zap.zig` module
   - Register object with `engine.set_global_object("Zap", obj)`
   - Add version properties: `Zap.version`, `Zap.engine`

2. Implement `Zap.file(path)`:
   - Native function that creates ZapFile object
   - Path resolution (relative to cwd)
   - Store path in private data
   - Return lazy reference (don't open file yet)

3. Create ZapFile class with properties:
   ```zig
   // Property getters (JSObjectCallAsPropertyGetCallback)
   - size: stat file, return size in bytes (or throw if not exists)
   - type: detect MIME from extension (text/plain default)
   - name: basename of path
   - lastModified: mtime from stat as milliseconds
   ```

4. MIME detection:
   - Simple extension mapping (.txt -> text/plain, .json -> application/json, etc.)
   - Default to "application/octet-stream" for unknown
   - Can enhance later

5. Error handling:
   - Properties throw if file doesn't exist
   - Proper JSC exception creation

**Deliverable:** `Zap.file("test.txt").size` works

---

### Phase 3: Threadpool Integration (plan-012c)

**Goal:** Configure libxev threadpool in Runtime for file operations

**Tasks:**
1. Add threadpool to Runtime struct:
   ```zig
   pub const Runtime = struct {
       // ... existing fields
       threadpool: xev.ThreadPool,
       threadpool_shutdown: bool,
   };
   ```

2. Initialize in `Runtime.init()`:
   ```zig
   const threadpool = try xev.ThreadPool.init(.{});
   // Store in runtime
   ```

3. Pass threadpool to loop:
   - Check if loop configuration accepts threadpool
   - Ensure file operations use it automatically

4. Shutdown sequence in `Runtime.deinit()`:
   ```zig
   if (!self.threadpool_shutdown) {
       self.threadpool.shutdown();
       self.threadpool_shutdown = true;
   }
   self.threadpool.deinit();
   ```

5. Document configuration:
   - Threadpool size (default vs custom)
   - Memory implications
   - When threads are spawned

**Deliverable:** Runtime has working threadpool for file operations

---

### Phase 4: Async File Reading (plan-012d)

**Goal:** Implement `file.text()`, `file.arrayBuffer()`, `file.bytes()` returning Promises

**Tasks:**

#### 4.1: Common File Reading Infrastructure

1. Create file operation context:
   ```zig
   const FileReadContext = struct {
       runtime: *Runtime,
       promise_resolve: c.JSObjectRef,
       promise_reject: c.JSObjectRef,
       path: []const u8,
       buffer: []u8,  // allocated for file contents
       xev_file: xev.File,
       completion: xev.Completion,
       read_type: enum { text, array_buffer, bytes },
   };
   ```

2. Generic read flow:
   - Open file with `std.fs.cwd().openFile()`
   - Get file size with `file.stat()`
   - Allocate buffer for contents
   - Create `xev.File.init(file)`
   - Submit `xev_file.read()` to loop
   - Protect Promise resolve/reject from GC
   - Return Promise to JS immediately

3. Completion callback:
   ```zig
   fn fileReadComplete(
       userdata: ?*FileReadContext,
       loop: *xev.Loop,
       c: *xev.Completion,
       result: xev.ReadError!usize,
   ) xev.CallbackAction {
       // On success: convert buffer to appropriate JS type, resolve Promise
       // On error: create error object, reject Promise
       // Cleanup: unprotect, free buffer, free context
       return .disarm;
   }
   ```

#### 4.2: Implement `file.text()`

1. Read file as in 4.1 with `read_type = .text`
2. In completion callback on success:
   - Validate UTF-8 with `std.unicode.utf8ValidateSlice()`
   - Create JSString with `JSStringCreateWithUTF8CString()`
   - Convert to JSValueRef
   - Call resolve function
3. On error:
   - Create Error object with message
   - Call reject function

#### 4.3: Research JSC ArrayBuffer APIs

Need these APIs:
- `JSObjectMakeArrayBufferWithBytesNoCopy()` - create ArrayBuffer from buffer (gives ownership)
- `JSObjectMakeTypedArray()` or similar for Uint8Array
- How to transfer ownership of Zig buffer to JSC GC
- Alternative: copy data if zero-copy not possible

#### 4.4: Implement `file.arrayBuffer()`

1. Read file as in 4.1 with `read_type = .array_buffer`
2. In completion callback on success:
   - Create ArrayBuffer from buffer using JSC API
   - Ideally zero-copy (transfer ownership to JSC)
   - Call resolve with ArrayBuffer
3. Handle errors same as text()

#### 4.5: Implement `file.bytes()`

1. Read file as in 4.1 with `read_type = .bytes`
2. In completion callback on success:
   - Create Uint8Array from buffer
   - Call resolve with Uint8Array
3. Handle errors same as text()

#### 4.6: Error Handling

All methods must handle:
- File not found (ENOENT) -> reject with "No such file"
- Permission denied (EACCES) -> reject with "Permission denied"
- Read errors -> reject with error message
- UTF-8 validation failure (text only) -> reject with encoding error
- Memory allocation failures -> reject appropriately

**Deliverable:** All three async read methods work with Promises

---

### Phase 5: Integration & Testing (plan-012e)

**Goal:** Comprehensive tests and documentation

**Tasks:**

1. Write test files:
   - `test-files/hello.txt` - simple text file
   - `test-files/binary.bin` - binary data
   - `test-files/large.txt` - larger file for performance

2. Write JS test scripts:
   ```js
   // test-file-text.js
   const file = Zap.file("test-files/hello.txt");
   console.log("size:", file.size);
   console.log("type:", file.type);
   const text = await file.text();
   console.log("text:", text);
   ```

3. Test all methods:
   - Each read method (text, arrayBuffer, bytes)
   - Metadata properties
   - Error cases (missing file, permissions)
   - Concurrent reads

4. Test integration with event loop:
   - File read + timer working together
   - Multiple concurrent file reads
   - No GC leaks (check `protected_count`)

5. Performance testing:
   - Various file sizes
   - Compare with native `std.fs` performance overhead
   - Threadpool scaling

6. Documentation:
   - Update CLAUDE.md with file I/O section
   - Document API in code comments
   - Create usage examples

7. Error message quality:
   - Clear, actionable error messages
   - Include path in errors where appropriate

**Deliverable:** Production-ready file reading API with tests

---

## Future Work (Deferred)

### File Writing
- `Zap.write(destination, data)` function
- Support string, ArrayBuffer, Uint8Array
- Use `xev.File.write()` with threadpool
- Return Promise<void>

### ReadableStream Support
- Complex: requires Stream API infrastructure
- `file.stream()` for streaming large files
- Needs backpressure, chunk handling
- Consider using `std.io.Reader` bridge

### Additional Methods
- `file.json()` - convenience for `JSON.parse(await file.text())`
- `file.exists()` - check existence without reading
- `file.slice(start, end)` - partial reads

### Write Support
- `file.writer()` - incremental writing (FileSink)
- Append mode support

### Advanced Features
- File watching for changes
- Memory-mapped files for large reads
- Streaming compression/decompression

---

## Technical Notes

### GC Protection Pattern

When storing JSObjectRef across async boundary:
```zig
// Before async operation:
c.JSValueProtect(ctx, obj);
self.protected_count += 1;

// In completion callback:
c.JSValueUnprotect(ctx, obj);
self.protected_count -= 1;
```

Must protect: Promise resolve/reject functions, any arguments

### Path Resolution

Use `std.fs.cwd().realpathAlloc()` for:
- Resolving relative paths
- Validating path exists (if needed)
- Getting absolute path for operations

### Memory Ownership

File operation contexts:
- Allocate with runtime allocator
- Store all needed data in context
- Free in completion callback (both success and error paths)
- No leaks even on errors

### Error Propagation

Pattern for async errors:
1. Catch Zig errors in completion callback
2. Convert to JS Error object with `engine.create_error()`
3. Call Promise reject with Error
4. Always cleanup resources

---

## Research References

- Bun file I/O API: https://bun.com/docs/api/file-io
- libxev main docs: https://github.com/mitchellh/libxev/blob/main/docs/xev.7.scd
- libxev Zig API: https://github.com/mitchellh/libxev/blob/main/docs/xev-zig.7.scd
- libxev threadpool: https://github.com/mitchellh/libxev/blob/main/docs/xev_threadpool.3.scd
- libxev file watcher: https://github.com/mitchellh/libxev/blob/main/src/watcher/file.zig
- Zero-alloc threadpools: https://zig.news/kprotty/resource-efficient-thread-pools-with-zig-3291
- JavaScriptCore docs: Need to find Promise APIs (JSObjectMakeDeferredPromise, etc.)

---

## Open Questions

1. **JSC Promise API**: Exact function names and signatures for creating/resolving Promises
2. **ArrayBuffer ownership**: Can we do zero-copy transfer of Zig buffer to JSC GC?
3. **Threadpool size**: What's a good default? How to make configurable?
4. **File descriptor lifecycle**: When to close? Before or after libxev completion?
5. **Streaming large files**: What size threshold should trigger streaming advice?
6. **MIME detection**: Use system magic number detection or just extensions?

---

## Success Criteria

- [ ] `Zap.file("test.txt").size` returns file size
- [ ] `await Zap.file("test.txt").text()` returns file contents as string
- [ ] `await Zap.file("test.txt").bytes()` returns Uint8Array
- [ ] `await Zap.file("test.txt").arrayBuffer()` returns ArrayBuffer
- [ ] File operations work concurrently with timers
- [ ] Non-existent file throws appropriate error
- [ ] No memory leaks (protected_count == 0 after completion)
- [ ] Performance is reasonable (within 2x of blocking std.fs reads)
