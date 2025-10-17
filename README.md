# Zap

A JavaScript runtime as an excuse to learn Zig

## Requirements

- **Zig**: Version 0.15.1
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
hyperfine --shell none --warmup 4 \
> './zig-out/bin/zap run examples/bench_console.js > /dev/null' \
> 'bun run examples/bench_console.js > /dev/null' \
> 'node examples/bench_console.js > /dev/null'
Benchmark 1: ./zig-out/bin/zap run examples/bench_console.js > /dev/null
 Time (mean ± σ):     805.4 ms ±   5.8 ms    [User: 802.7 ms, System: 5.6 ms]
 Range (min … max):   798.1 ms … 814.8 ms    10 runs

Benchmark 2: bun run examples/bench_console.js > /dev/null
 Time (mean ± σ):     789.8 ms ±   7.5 ms    [User: 493.7 ms, System: 303.0 ms]
 Range (min … max):   783.3 ms … 809.3 ms    10 runs

Benchmark 3: node examples/bench_console.js > /dev/null
 Time (mean ± σ):      2.745 s ±  0.044 s    [User: 2.459 s, System: 0.349 s]
 Range (min … max):    2.686 s …  2.822 s    10 runs

Summary
 bun run examples/bench_console.js > /dev/null ran
   1.02 ± 0.01 times faster than ./zig-out/bin/zap run examples/bench_console.js > /dev/null
   3.48 ± 0.06 times faster than node examples/bench_console.js > /dev/null
```
