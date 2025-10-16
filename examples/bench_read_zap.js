// Read benchmark for Zap - lots of small files
// Tests Zap.file().text() performance with configurable workload

// === Configuration ===
const FILE_COUNT = 1000;        // Number of files to read
const FILE_SIZE = 128;          // Approximate size of each file (bytes)
const CONCURRENT_READS = 50;    // Number of concurrent reads
const TEST_DIR = "/tmp/bench-zap-read";
const CLEANUP = true;           // Clean up test files after benchmark

// === Helper Functions ===
function generateData(size, index) {
    // Generate pseudo-random data of specified size
    const prefix = `File ${index}: `;
    const remaining = size - prefix.length;
    const content = "x".repeat(Math.max(0, remaining));
    return prefix + content;
}

async function setupTestFiles() {
    console.log("\n=== Setup: Creating Test Files ===");
    console.log(`Creating ${FILE_COUNT} test files...`);

    const startTime = Date.now();

    for (let i = 0; i < FILE_COUNT; i++) {
        const path = `${TEST_DIR}/file-${i}.txt`;
        const data = generateData(FILE_SIZE, i);
        await Zap.write(path, data);

        if ((i + 1) % 250 === 0) {
            console.log(`  ${i + 1}/${FILE_COUNT} files created`);
        }
    }

    const endTime = Date.now();
    const setupTime = (endTime - startTime) / 1000;
    console.log(`Setup complete in ${setupTime.toFixed(3)}s`);
}

async function cleanup(dir, count) {
    console.log(`\nCleaning up ${count} test files...`);
    // Note: Zap doesn't have rmdir/unlink yet
    // In production, you'd delete the files
    console.log("(Cleanup not implemented - files remain in /tmp)");
}

// === Sequential Read Benchmark ===
async function benchmarkSequential() {
    console.log("\n=== Sequential Reads ===");
    console.log(`Reading ${FILE_COUNT} files of ~${FILE_SIZE} bytes each...`);

    const startTime = Date.now();
    let totalBytesRead = 0;

    for (let i = 0; i < FILE_COUNT; i++) {
        const path = `${TEST_DIR}/file-${i}.txt`;
        const content = await Zap.file(path).text();
        totalBytesRead += content.length;

        // Progress reporting
        if ((i + 1) % 100 === 0) {
            const elapsed = ((Date.now() - startTime) / 1000).toFixed(2);
            console.log(`  ${i + 1}/${FILE_COUNT} files read (${elapsed}s)`);
        }
    }

    const endTime = Date.now();
    const totalTime = (endTime - startTime) / 1000; // seconds
    const totalMB = totalBytesRead / (1024 * 1024);

    console.log("\nSequential Results:");
    console.log(`  Total time: ${totalTime.toFixed(3)}s`);
    console.log(`  Files read: ${FILE_COUNT}`);
    console.log(`  Total size: ${totalMB.toFixed(2)} MB`);
    console.log(`  Throughput: ${(FILE_COUNT / totalTime).toFixed(2)} files/sec`);
    console.log(`  Throughput: ${(totalMB / totalTime).toFixed(2)} MB/sec`);
    console.log(`  Avg time per file: ${(totalTime * 1000 / FILE_COUNT).toFixed(3)} ms`);

    return { totalTime, filesPerSec: FILE_COUNT / totalTime, mbPerSec: totalMB / totalTime };
}

// === Concurrent Read Benchmark ===
async function benchmarkConcurrent() {
    console.log("\n=== Concurrent Reads ===");
    console.log(`Reading ${FILE_COUNT} files with ${CONCURRENT_READS} concurrent operations...`);

    const startTime = Date.now();
    let completed = 0;
    let totalBytesRead = 0;

    // Read in batches
    for (let batch = 0; batch < FILE_COUNT; batch += CONCURRENT_READS) {
        const batchSize = Math.min(CONCURRENT_READS, FILE_COUNT - batch);
        const promises = [];

        for (let i = 0; i < batchSize; i++) {
            const fileIndex = batch + i;
            const path = `${TEST_DIR}/file-${fileIndex}.txt`;
            promises.push(Zap.file(path).text());
        }

        const results = await Promise.all(promises);

        // Sum bytes read
        for (const content of results) {
            totalBytesRead += content.length;
        }

        completed += batchSize;

        // Progress reporting
        if (completed % 100 === 0 || completed === FILE_COUNT) {
            const elapsed = ((Date.now() - startTime) / 1000).toFixed(2);
            console.log(`  ${completed}/${FILE_COUNT} files read (${elapsed}s)`);
        }
    }

    const endTime = Date.now();
    const totalTime = (endTime - startTime) / 1000; // seconds
    const totalMB = totalBytesRead / (1024 * 1024);

    console.log("\nConcurrent Results:");
    console.log(`  Total time: ${totalTime.toFixed(3)}s`);
    console.log(`  Files read: ${FILE_COUNT}`);
    console.log(`  Total size: ${totalMB.toFixed(2)} MB`);
    console.log(`  Throughput: ${(FILE_COUNT / totalTime).toFixed(2)} files/sec`);
    console.log(`  Throughput: ${(totalMB / totalTime).toFixed(2)} MB/sec`);
    console.log(`  Avg time per file: ${(totalTime * 1000 / FILE_COUNT).toFixed(3)} ms`);
    console.log(`  Speedup vs sequential: ${(seqResult.totalTime / totalTime).toFixed(2)}x`);

    return { totalTime, filesPerSec: FILE_COUNT / totalTime, mbPerSec: totalMB / totalTime };
}

// === Main Benchmark ===
let seqResult;

console.log("=== Zap Read Benchmark ===");
console.log(`Configuration:`);
console.log(`  Files: ${FILE_COUNT}`);
console.log(`  File size: ${FILE_SIZE} bytes`);
console.log(`  Concurrent ops: ${CONCURRENT_READS}`);
console.log(`  Test directory: ${TEST_DIR}`);

setupTestFiles()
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
            return cleanup(TEST_DIR, FILE_COUNT);
        }
    })
    .then(() => {
        console.log("\n=== Benchmark Complete ===");
    })
    .catch((err) => {
        console.error("Benchmark failed:", err);
        throw err;
    });
