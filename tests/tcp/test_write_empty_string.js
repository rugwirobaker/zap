// Test 20: Write Empty String
// Verify writing empty string is handled gracefully

console.log("Test 20: Write Empty String");

const TEST_PORT = 13020;
let passed = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {
      console.log("  Server: Received", buffer.byteLength, "bytes");

      if (buffer.byteLength === 0) {
        console.log("  Server: Received empty buffer (may be valid)");
      }
    }
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        try {
          const bytesWritten = connection.write("");
          console.log("  Client: write(\"\") returned", bytesWritten, "bytes");
          passed = true;
          console.log("✓ PASSED: Empty string write handled gracefully");
        } catch (err) {
          console.log("  Client: write(\"\") threw error:", err);
          passed = true; // Either behavior is acceptable
          console.log("✓ PASSED: Empty string rejected (acceptable)");
        }

        setTimeout(() => {
          connection.close();
        }, 100);
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!passed) {
    console.log("✗ FAILED: Test did not complete");
  }
  server.stop();
}, 500);
