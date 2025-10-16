// Write benchmark for Bun - lots of small files
// Tests Bun.write() performance with configurable workload

// === Configuration ===
const FILE_COUNT = 1000;        // Number of files to write
const FILE_SIZE = 128;          // Approximate size of each file (bytes)
const CONCURRENT_WRITES = 50;   // Number of concurrent writes
const TEST_DIR = "/tmp/bench-bun-write";
const CLEANUP = true;           // Clean up test files after benchmark

// === Helper Functions ===
function generateData(size, index) {
    // Generate pseudo-random data of specified size
    const prefix = `File ${index}: `;
    const remaining = size - prefix.length;
    const content = "x".repeat(Math.max(0, remaining));
    return prefix + content;
}

async function ensureDir(path) {
    // Create directory using mkdir shell command via Zap (once mkdir API exists)
    // For now, directories must be created manually: mkdir -p /tmp/bench-*
}

async function cleanup(dir, count) {
    console.log(`\nCleaning up ${count} test files...`);
    // Note: Bun doesn't have rmdir/unlink yet
    // In production, you'd delete the files
    console.log("(Cleanup not implemented - files remain in /tmp)");
}

// === Sequential Write Benchmark ===
async function benchmarkSequential() {
    console.log("\n=== Sequential Writes ===");
    console.log(`Writing ${FILE_COUNT} files of ~${FILE_SIZE} bytes each...`);

    const startTime = Date.now();

    for (let i = 0; i < FILE_COUNT; i++) {
        const path = `${TEST_DIR}/file-${i}.txt`;
        const data = generateData(FILE_SIZE, i);
        await Bun.write(path, data);

        // Progress reporting
        if ((i + 1) % 100 === 0) {
            const elapsed = ((Date.now() - startTime) / 1000).toFixed(2);
            console.log(`  ${i + 1}/${FILE_COUNT} files written (${elapsed}s)`);
        }
    }

    const endTime = Date.now();
    const totalTime = (endTime - startTime) / 1000; // seconds
    const totalBytes = FILE_COUNT * FILE_SIZE;
    const totalMB = totalBytes / (1024 * 1024);

    console.log("\nSequential Results:");
    console.log(`  Total time: ${totalTime.toFixed(3)}s`);
    console.log(`  Files written: ${FILE_COUNT}`);
    console.log(`  Total size: ${totalMB.toFixed(2)} MB`);
    console.log(`  Throughput: ${(FILE_COUNT / totalTime).toFixed(2)} files/sec`);
    console.log(`  Throughput: ${(totalMB / totalTime).toFixed(2)} MB/sec`);
    console.log(`  Avg time per file: ${(totalTime * 1000 / FILE_COUNT).toFixed(3)} ms`);

    return { totalTime, filesPerSec: FILE_COUNT / totalTime, mbPerSec: totalMB / totalTime };
}

// === Concurrent Write Benchmark ===
async function benchmarkConcurrent() {
    console.log("\n=== Concurrent Writes ===");
    console.log(`Writing ${FILE_COUNT} files with ${CONCURRENT_WRITES} concurrent operations...`);

    const startTime = Date.now();
    let completed = 0;

    // Write in batches
    for (let batch = 0; batch < FILE_COUNT; batch += CONCURRENT_WRITES) {
        const batchSize = Math.min(CONCURRENT_WRITES, FILE_COUNT - batch);
        const promises = [];

        for (let i = 0; i < batchSize; i++) {
            const fileIndex = batch + i;
            const path = `${TEST_DIR}/file-concurrent-${fileIndex}.txt`;
            const data = generateData(FILE_SIZE, fileIndex);
            promises.push(Bun.write(path, data));
        }

        await Promise.all(promises);
        completed += batchSize;

        // Progress reporting
        if (completed % 100 === 0 || completed === FILE_COUNT) {
            const elapsed = ((Date.now() - startTime) / 1000).toFixed(2);
            console.log(`  ${completed}/${FILE_COUNT} files written (${elapsed}s)`);
        }
    }

    const endTime = Date.now();
    const totalTime = (endTime - startTime) / 1000; // seconds
    const totalBytes = FILE_COUNT * FILE_SIZE;
    const totalMB = totalBytes / (1024 * 1024);

    console.log("\nConcurrent Results:");
    console.log(`  Total time: ${totalTime.toFixed(3)}s`);
    console.log(`  Files written: ${FILE_COUNT}`);
    console.log(`  Total size: ${totalMB.toFixed(2)} MB`);
    console.log(`  Throughput: ${(FILE_COUNT / totalTime).toFixed(2)} files/sec`);
    console.log(`  Throughput: ${(totalMB / totalTime).toFixed(2)} MB/sec`);
    console.log(`  Avg time per file: ${(totalTime * 1000 / FILE_COUNT).toFixed(3)} ms`);
    console.log(`  Speedup vs sequential: ${(seqResult.totalTime / totalTime).toFixed(2)}x`);

    return { totalTime, filesPerSec: FILE_COUNT / totalTime, mbPerSec: totalMB / totalTime };
}

// === Main Benchmark ===
let seqResult;

console.log("=== Bun Write Benchmark ===");
console.log(`Configuration:`);
console.log(`  Files: ${FILE_COUNT}`);
console.log(`  File size: ${FILE_SIZE} bytes`);
console.log(`  Concurrent ops: ${CONCURRENT_WRITES}`);
console.log(`  Test directory: ${TEST_DIR}`);

ensureDir(TEST_DIR)
    .then(() => {
        // Run sequential benchmark
        return benchmarkSequential();
    })
    .then((result) => {
        seqResult = result;
        // Run concurrent benchmark
        return benchmarkConcurrent();
    })
    .then((concResult) => {
        // Summary
        console.log("\n=== Summary ===");
        console.log("Sequential:");
        console.log(`  ${seqResult.filesPerSec.toFixed(2)} files/sec, ${seqResult.mbPerSec.toFixed(2)} MB/sec`);
        console.log("Concurrent:");
        console.log(`  ${concResult.filesPerSec.toFixed(2)} files/sec, ${concResult.mbPerSec.toFixed(2)} MB/sec`);
        console.log(`  ${(concResult.filesPerSec / seqResult.filesPerSec).toFixed(2)}x faster`);

        if (CLEANUP) {
            return cleanup(TEST_DIR, FILE_COUNT * 2); // *2 for both sequential and concurrent
        }
    })
    .then(() => {
        console.log("\n=== Benchmark Complete ===");
    })
    .catch((err) => {
        console.error("Benchmark failed:", err);
        throw err;
    });
