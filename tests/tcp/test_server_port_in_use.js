// Test 6: Server Port In Use
// Verify attempting to bind to an already-used port fails

console.log("Test 6: Server Port In Use");

const TEST_PORT = 13006;

try {
  // Create first server
  const server1 = Zap.listen({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {}
    }
  });

  console.log("  First server started on port", TEST_PORT);

  // Try to create second server on same port
  try {
    const server2 = Zap.listen({
      hostname: "127.0.0.1",
      port: TEST_PORT,
      socket: {
        data(connection, buffer) {}
      }
    });

    console.log("✗ FAILED: Second server should not have been created");
    server2.stop();
  } catch (err) {
    console.log("  Second server failed as expected:", err);
    console.log("✓ PASSED: Port in use error handled correctly");
  }

  // Cleanup
  server1.stop();

} catch (err) {
  console.log("✗ FAILED: Unexpected exception:", err);
}
