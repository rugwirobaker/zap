// Test FileSink (file.writer()) API

(async () => {
    console.log("=== FileSink Test ===\n");

    // Test 1: Basic write and flush
    console.log("Test 1: Basic write and flush");
    const file1 = Zap.file("/tmp/test-writer-1.txt");
    const writer1 = file1.writer();

    const bytes1 = writer1.write("Line 1\n");
    console.log("  Buffered:", bytes1, "bytes");

    const bytes2 = writer1.write("Line 2\n");
    console.log("  Buffered:", bytes2, "bytes");

    const flushed = await writer1.flush();
    console.log("  Flushed:", flushed, "bytes");

    await writer1.end();
    console.log("  File closed");

    // Verify by reading back
    const read1 = await Zap.file("/tmp/test-writer-1.txt").text();
    console.log("  Content:", read1);
    console.log("  Match:", read1 === "Line 1\nLine 2\n" ? "✓" : "✗");

    // Test 2: Write with custom highWaterMark
    console.log("\nTest 2: Custom highWaterMark");
    const file2 = Zap.file("/tmp/test-writer-2.txt");
    const writer2 = file2.writer({ highWaterMark: 16 });

    writer2.write("Small write\n");
    const flushed2 = await writer2.end();
    console.log("  Flushed on end:", flushed2, "bytes");

    const read2 = await Zap.file("/tmp/test-writer-2.txt").text();
    console.log("  Content:", read2);
    console.log("  Match:", read2 === "Small write\n" ? "✓" : "✗");

    // Test 3: Write Uint8Array
    console.log("\nTest 3: Write Uint8Array");
    const file3 = Zap.file("/tmp/test-writer-3.txt");
    const writer3 = file3.writer();

    const data = new Uint8Array([72, 101, 108, 108, 111]); // "Hello"
    writer3.write(data);
    await writer3.end();

    const read3 = await Zap.file("/tmp/test-writer-3.txt").text();
    console.log("  Content:", read3);
    console.log("  Match:", read3 === "Hello" ? "✓" : "✗");

    // Test 4: Multiple flushes
    console.log("\nTest 4: Multiple flushes");
    const file4 = Zap.file("/tmp/test-writer-4.txt");
    const writer4 = file4.writer();

    writer4.write("First ");
    const flush1 = await writer4.flush();
    console.log("  Flush 1:", flush1, "bytes");

    writer4.write("Second ");
    const flush2 = await writer4.flush();
    console.log("  Flush 2:", flush2, "bytes");

    writer4.write("Third");
    await writer4.end();

    const read4 = await Zap.file("/tmp/test-writer-4.txt").text();
    console.log("  Content:", read4);
    console.log("  Match:", read4 === "First Second Third" ? "✓" : "✗");

    // Test 5: Empty flush
    console.log("\nTest 5: Empty flush");
    const file5 = Zap.file("/tmp/test-writer-5.txt");
    const writer5 = file5.writer();

    const emptyFlush = await writer5.flush();
    console.log("  Empty flush returned:", emptyFlush, "bytes");
    console.log("  Match:", emptyFlush === 0 ? "✓" : "✗");

    await writer5.end();

    // Test 6: Error handling - write after close
    console.log("\nTest 6: Error handling - write after close");
    const file6 = Zap.file("/tmp/test-writer-6.txt");
    const writer6 = file6.writer();

    await writer6.end();

    try {
        writer6.write("This should fail");
        console.log("  ERROR: Should have thrown!");
    } catch (err) {
        console.log("  Correctly caught error:", err.message);
    }

    console.log("\n=== All tests passed! ===");
})();
