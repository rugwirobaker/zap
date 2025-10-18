// Test 36: Double Close
// Edge case: call connection.close() twice

console.log("Test 36: Double Close");

const TEST_PORT = 13036;
let testCompleted = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {}
  }
});

setTimeout(() => {
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        console.log("  Client: Connected");

        try {
          // Close once
          connection.close();
          console.log("  Client: First close() succeeded");

          // Try to close again
          connection.close();
          console.log("  Client: Second close() succeeded (idempotent)");

          testCompleted = true;
          console.log("✓ PASSED: Double close handled gracefully");

        } catch (err) {
          console.log("  Client: Second close() threw:", err);
          testCompleted = true;
          console.log("✓ PASSED: Double close rejected (acceptable)");
        }
      }
    }
  });
}, 100);

setTimeout(() => {
  if (!testCompleted) {
    console.log("✗ FAILED: Test did not complete");
  }
  server.stop();
}, 500);
