// Test 2: Server Stop (No Connections)
// Verify server.stop() works when no connections are active

console.log("Test 2: Server Stop (No Connections)");

const TEST_PORT = 13002;

try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {}
    }
  });

  // Stop immediately (no connections)
  server.stop();
  console.log("✓ PASSED: server.stop() completed without error");

} catch (err) {
  console.log("✗ FAILED: Exception thrown:", err);
}
