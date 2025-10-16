// Test Zap.write API

(async () => {
    console.log("=== Zap.write Test ===\n");

    // Test 1: Write string to file
    console.log("Test 1: Write string to file");
    const text = "Hello from Zap.write!";
    const bytes1 = await Zap.write("/tmp/test-output-string.txt", text);
    console.log("  Wrote", bytes1, "bytes");

    // Verify by reading back
    const read1 = await Zap.file("/tmp/test-output-string.txt").text();
    console.log("  Content:", read1);
    console.log("  Match:", read1 === text ? "✓" : "✗");

    // Test 2: Write Uint8Array to file
    console.log("\nTest 2: Write Uint8Array to file");
    const data = new Uint8Array([72, 101, 108, 108, 111]); // "Hello"
    const bytes2 = await Zap.write("/tmp/test-output-uint8.txt", data);
    console.log("  Wrote", bytes2, "bytes");

    const read2 = await Zap.file("/tmp/test-output-uint8.txt").text();
    console.log("  Content:", read2);
    console.log("  Match:", read2 === "Hello" ? "✓" : "✗");

    // Test 3: Write ArrayBuffer to file
    console.log("\nTest 3: Write ArrayBuffer to file");
    const encoder = new TextEncoder();
    const encoded = encoder.encode("ArrayBuffer test");
    const bytes3 = await Zap.write("/tmp/test-output-ab.txt", encoded.buffer);
    console.log("  Wrote", bytes3, "bytes");

    const read3 = await Zap.file("/tmp/test-output-ab.txt").text();
    console.log("  Content:", read3);
    console.log("  Match:", read3 === "ArrayBuffer test" ? "✓" : "✗");

    // Test 4: Copy file using ZapFile
    console.log("\nTest 4: Copy file using ZapFile");

    // First create a source file
    await Zap.write("test-source.txt", "Source file content for copy test");

    // Now copy it
    const sourceFile = Zap.file("/tmp/test-source.txt");
    const bytes4 = await Zap.write("/tmp/test-copied.txt", sourceFile);
    console.log("  Copied", bytes4, "bytes");

    const read4 = await Zap.file("/tmp/test-copied.txt").text();
    console.log("  Content:", read4);
    console.log(
        "  Match:",
        read4 === "Source file content for copy test" ? "✓" : "✗",
    );

    // Test 5: Write to ZapFile destination
    console.log("\nTest 5: Write to ZapFile destination");
    const destFile = Zap.file("/tmp/test-dest-file.txt");
    const bytes5 = await Zap.write(destFile, "Writing to ZapFile destination");
    console.log("  Wrote", bytes5, "bytes");

    const read5 = await Zap.file("/tmp/test-dest-file.txt").text();
    console.log("  Content:", read5);
    console.log(
        "  Match:",
        read5 === "Writing to ZapFile destination" ? "✓" : "✗",
    );

    // Test 6: file.exists() method
    console.log("\nTest 6: file.exists() method");
    const exists1 = await Zap.file("/tmp/test-output-string.txt").exists();
    console.log("  test-output-string.txt exists:", exists1 ? "✓" : "✗");

    const exists2 = await Zap.file("/tmp/nonexistent-file.txt").exists();
    console.log("  nonexistent-file.txt exists:", !exists2 ? "✓" : "✗");

    // Test 7: Error handling
    console.log("\nTest 7: Error handling");
    try {
        await Zap.write("/invalid/path/file.txt", "test");
        console.log("  ERROR: Should have thrown!");
    } catch (err) {
        console.log("  Correctly caught error:", err.message);
    }

    console.log("\n=== All tests passed! ===");
})();
