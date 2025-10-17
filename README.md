# Zap

A JavaScript runtime as an excuse to learn Zig

## Requirements

- **Zig**: Latest stable version
- **JavaScriptCore**: Version 2.48.7 (javascriptcoregtk-4.0)
  ```bash
  # Install on Ubuntu/Debian
  sudo apt install libjavascriptcoregtk-4.0-dev
  ```

## Building

Zap uses Zig's build system. Default build mode is Debug (unoptimized with debug symbols for development and profiling):

```bash
# Debug build (default)
zig build

# Release build (optimized for speed)
zig build -Doptimize=ReleaseFast

# Check compilation without building
zig build check
```

Other build modes:
- `ReleaseSafe`: Optimized with safety checks
- `ReleaseSmall`: Optimized for binary size

## Testing

Run the test suite:

```bash
zig build test
```

## Running

Execute JavaScript files:

```bash
# Build and run
zig build run -- <script.js>

# Example
zig build run -- examples/hello.js
```

## Features

### File I/O
Zap provides a Bun-compatible file I/O API with performance-focused design:

- `Zap.file(path)` - Lazy file references with properties (size, type, name, lastModified)
- `Zap.write(destination, data)` - Fast async writes (no fsync for performance)
- `file.writer()` - Incremental writes with buffering
- `writer.flush()` - Explicit fsync for durability when needed

**Performance vs Durability:**
- `Zap.write()`: Fast by default (no fsync) - 16,000+ files/sec
- `writer.flush()`: Durable when needed (with fsync) - explicit control

See [docs/zap-file-io.md](docs/zap-file-io.md) for detailed documentation.

### Timers
- `setTimeout(callback, delay)` / `clearTimeout(id)`
- `setInterval(callback, delay)` / `clearInterval(id)`
- Priority queue-based scheduler with libxev event loop integration

### Console
- `console.log()` - Standard output with async I/O via io_uring

## Benchmark vs bun

Everytime we make a change we benchmark against bun and sometimes against node:

```bash
# Build optimized for speed
zig build -Doptimize=ReleaseFast
# use hyperfine to compare the two running a looping script that call console.log
hyperfine './zig-out/bin/zap run examples/benchmarks.js > /dev/null' \
'bun run examples/benchmarks.js > /dev/null'
Benchmark 1: ./zig-out/bin/zap run examples/benchmarks.js > /dev/null
 Time (mean ± σ):      1.896 s ±  0.034 s    [User: 1.532 s, System: 0.380 s]
 Range (min … max):    1.869 s …  1.965 s    10 runs

Benchmark 2: bun run examples/benchmarks.js > /dev/null
 Time (mean ± σ):     999.1 ms ±   6.7 ms    [User: 680.0 ms, System: 330.6 ms]
 Range (min … max):   990.4 ms … 1013.0 ms    10 runs

Summary
 bun run examples/benchmarks.js > /dev/null ran
   1.90 ± 0.04 times faster than ./zig-out/bin/zap run examples/benchmarks.js > /dev/null
```
