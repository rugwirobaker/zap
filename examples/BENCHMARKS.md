# File I/O Benchmarks

Benchmarks to compare Zap vs Bun file I/O performance with lots of small files.

## Setup

Create the test directories first:
```bash
mkdir -p /tmp/bench-zap-write /tmp/bench-zap-read /tmp/bench-bun-write /tmp/bench-bun-read
```

## Running Benchmarks

### Write Benchmarks
```bash
# Zap
zig build run -- run examples/bench_write-zap.js

# Bun
bun run examples/bench_write_bun.js
```

### Read Benchmarks
```bash
# Zap
zig build run -- run examples/bench_read_zap.js

# Bun
bun run examples/bench_read_bun.js
```

## Configuration

Each benchmark has configurable parameters at the top:
- `FILE_COUNT`: Number of files (default: 1000)
- `FILE_SIZE`: Size of each file in bytes (default: 128)
- `CONCURRENT_READS/WRITES`: Concurrent operations (default: 50)

## What's Measured

- **Sequential operations**: One file at a time
- **Concurrent operations**: Multiple files in parallel using `Promise.all()`
- **Metrics**: Total time, throughput (files/sec, MB/sec), avg time per file, speedup

## Known Issues

- Directories must be created manually (Zap doesn't have mkdir yet)
- Cleanup not implemented (test files remain in /tmp)
- Errors in file writes may be silently swallowed if directory doesn't exist - FIXED
