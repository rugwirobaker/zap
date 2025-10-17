// Test that Zap.write() is fast (no fsync) but writer.flush() is durable (with fsync)

(async function() {
    console.log("=== Test 1: Zap.write() (should be fast, no fsync) ===");
    const start1 = Date.now();
    await Zap.write("/tmp/test-zap-fast.txt", "Hello World");
    const duration1 = Date.now() - start1;
    console.log(`Zap.write() took: ${duration1}ms`);

    console.log("\n=== Test 2: writer.write() + flush() (should be slower, has fsync) ===");
    const file = Zap.file("/tmp/test-zap-durable.txt");
    const writer = file.writer();

    const start2 = Date.now();
    await writer.write("Hello World");
    await writer.flush(); // This should call fsync
    const duration2 = Date.now() - start2;
    console.log(`writer.write() + flush() took: ${duration2}ms`);

    await writer.end();

    console.log(`\nflush() was ${(duration2 / duration1).toFixed(1)}x slower (expected due to fsync)`);
})();
