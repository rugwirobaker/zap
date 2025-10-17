# Zap File I/O Implementation

This document describes Zap's file I/O API implementation, including performance characteristics, durability guarantees, and design decisions.

## API Overview

Zap provides a Bun-compatible file I/O API with two main interfaces:

### 1. `Zap.file(path)` - Lazy File References

Creates a `ZapFile` object representing a file on disk:

```javascript
const file = Zap.file("example.txt");
console.log(file.size);          // File size in bytes
console.log(file.type);          // MIME type
console.log(file.name);          // Basename
console.log(file.lastModified);  // Timestamp in milliseconds
```

### 2. `Zap.write(destination, data)` - Fast One-Shot Writes

Writes data to a file asynchronously:

```javascript
// Write string
await Zap.write("output.txt", "Hello World");

// Write binary data
const data = new Uint8Array([1, 2, 3, 4]);
await Zap.write("output.bin", data);
```

### 3. `file.writer()` - Incremental Writing with FileSink

For buffered, incremental writes:

```javascript
const file = Zap.file("output.txt");
const writer = file.writer();

await writer.write("line 1\n");
await writer.write("line 2\n");
await writer.flush();  // Flush buffer to disk
await writer.end();    // Flush and close
```

## Durability Guarantees

**Key Design Decision:** Zap prioritizes performance by default, with opt-in durability.

### `Zap.write()` - Fast, No fsync

```javascript
await Zap.write("file.txt", "data");  // Does NOT call fsync
```

**Behavior:**
- Writes data to kernel page cache (not disk)
- Does NOT call `fsync()` or `fdatasync()`
- **~53x faster** than with fsync
- Data may be lost if system crashes before OS flushes (typically within 30 seconds)

**Use case:** High-throughput scenarios where occasional data loss is acceptable (logs, caches, temporary files)

### `writer.flush()` - Durable, With fsync

```javascript
const writer = file.writer();
await writer.write("important data");
await writer.flush();  // Calls fsync() - data guaranteed on disk
```

**Behavior:**
- Flushes buffer to kernel page cache
- **Calls `fsync()`** to ensure data reaches physical disk
- Blocks until data is physically written
- **~9x slower** than write without fsync
- Data survives system crashes

**Use case:** Critical data that must survive crashes (configuration files, database writes, financial data)

### `writer.end()` - Also Calls fsync

```javascript
await writer.end();  // Flushes buffer AND calls fsync()
```

## Performance Comparison

From benchmarks (1000 files, 128 bytes each):

| Operation | Files/sec | Relative Speed | fsync? |
|-----------|-----------|----------------|--------|
| Bun.write() | 31,250 | 1.0x (baseline) | No |
| Zap.write() (with fsync) | 310 | 0.01x | Yes |
| Zap.write() (no fsync) | 16,393 | 0.52x | No |
| Zap writer.flush() | ~1,800 | 0.06x | Yes |

**Key takeaway:** Removing fsync from `Zap.write()` gave a **53x performance improvement**, bringing Zap within 2x of Bun's performance.

## Implementation Details

### Architecture

Zap uses **libxev** (cross-platform event loop) with **io_uring** on Linux for async I/O:

- **File operations:** Submitted to io_uring via `xev.File.write()`
- **Event loop:** Single reusable io_uring instance
- **Promise integration:** Native JavaScript Promise support via JSC
- **Memory management:** Zero-copy buffer transfer to JavaScript for reads

### System Calls

#### Writes (without fsync):
```
openat() -> write via io_uring -> close()
```

#### Writes (with fsync):
```
openat() -> write via io_uring -> fsync() -> close()
```

### Code Locations

- **File I/O implementation:** `src/sys/file.zig`
- **fsync behavior:** `src/sys/file.zig:212` (Zap.write), `src/sys/file.zig:1124` (flush), `src/sys/file.zig:1187` (end)
- **Runtime integration:** `src/runtime.zig` (event loop submission)

## When to Use What

### Use `Zap.write()` for:
- High-volume logging
- Temporary files
- Cache files
- Data that can be regenerated
- Performance-critical paths
- Most web application use cases

### Use `writer.flush()` for:
- Configuration files
- User data that cannot be lost
- Financial transactions
- State that must survive crashes
- Database-like durability needs
- When you explicitly need fsync semantics

## Comparison with Bun

| Feature | Bun | Zap |
|---------|-----|-----|
| `Bun/Zap.write()` fsync | No | No |
| `writer.flush()` fsync | No | **Yes** |
| `writer.end()` fsync | No | **Yes** |
| Performance (write) | 1.0x | ~0.5x |
| Durability options | None | **flush()/end()** |

**Zap provides explicit durability control that Bun does not.**

## Philosophy

Most JavaScript runtimes (Node.js, Deno, Bun) prioritize performance over durability for file I/O, relying on:

1. The OS eventually flushing data to disk
2. System crashes being rare enough for data loss to be acceptable
3. Databases handling durability for critical data

Zap follows this pattern for `Zap.write()` but **additionally provides explicit durability** via `writer.flush()` for use cases that require it, without forcing all writes to pay the performance penalty.

This design gives developers the choice:
- **Fast by default** (like other runtimes)
- **Durable when needed** (like databases)

## Testing

Run the fsync behavior test:

```bash
zig build
./zig-out/bin/zap run examples/test_zap_fsync.js
```

Or verify with strace:

```bash
strace -e fsync ./zig-out/bin/zap run examples/test_zap_fsync.js
```

Expected output:
- `Zap.write()`: No fsync calls
- `writer.flush()`: One fsync call
- `writer.end()`: One fsync call

## Future Work

- [ ] Support top-level await (currently requires async IIFE wrapper)
- [ ] Add optional `{ fsync: boolean }` parameter to `Zap.write()`
- [ ] Benchmark io_uring batching for concurrent writes
- [ ] Implement `file.delete()` and other missing Blob methods
- [ ] Add `highWaterMark` support for writer buffering

## References

- Bun file I/O docs: https://bun.sh/docs/api/file-io
- libxev: https://github.com/mitchellh/libxev
- io_uring: https://kernel.dk/io_uring.pdf
- POSIX fsync: https://man7.org/linux/man-pages/man2/fsync.2.html
