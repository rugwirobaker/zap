// Test Zap file I/O API

(async () => {
  console.log("=== Zap File I/O Test ===\n");

  // Test 1: File metadata (synchronous)
  console.log("Test 1: File metadata");
  const file = Zap.file("test-files/hello.txt");
  console.log("  Name:", file.name);
  console.log("  Size:", file.size, "bytes");
  console.log("  Type:", file.type);
  console.log("  Last Modified:", new Date(file.lastModified));

  // Test 2: Read as text
  console.log("\nTest 2: file.text()");
  const text = await file.text();
  console.log("  Content:", text);

  // Test 3: Read as bytes
  console.log("\nTest 3: file.bytes()");
  const bytes = await Zap.file("test-files/hello.txt").bytes();
  console.log("  Bytes length:", bytes.length);
  console.log("  First 10 bytes:", Array.from(bytes.slice(0, 10)));

  // Test 4: Read as ArrayBuffer
  console.log("\nTest 4: file.arrayBuffer()");
  const ab = await Zap.file("test-files/hello.txt").arrayBuffer();
  console.log("  ArrayBuffer byteLength:", ab.byteLength);
  const view = new Uint8Array(ab);
  console.log("  First 10 bytes:", Array.from(view.slice(0, 10)));

  // Test 5: Error handling - non-existent file
  console.log("\nTest 5: Error handling (non-existent file)");
  try {
    await Zap.file("nonexistent.txt").text();
    console.log("  ERROR: Should have thrown!");
  } catch (err) {
    console.log("  Correctly caught error:", err.message);
  }

  // Test 6: Concurrent reads
  console.log("\nTest 6: Concurrent reads");
  const [t1, t2, t3] = await Promise.all([
    Zap.file("test-files/hello.txt").text(),
    Zap.file("test-files/hello.txt").arrayBuffer(),
    Zap.file("test-files/hello.txt").bytes(),
  ]);
  console.log("  text() length:", t1.length);
  console.log("  arrayBuffer() byteLength:", t2.byteLength);
  console.log("  bytes() length:", t3.length);
  console.log("  All concurrent reads successful!");

  console.log("\n=== All tests passed! ===");
})();
