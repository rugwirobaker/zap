// Test 5: Server Unref
// Verify server.unref() can be called without errors
// (Note: Testing that it actually allows process exit requires external orchestration)

console.log("Test 5: Server Unref");

const TEST_PORT = 13005;

try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {}
    }
  });

  // Call unref
  server.unref();
  console.log("✓ PASSED: server.unref() completed without error");

  // Cleanup
  server.stop();

} catch (err) {
  console.log("✗ FAILED: Exception thrown:", err);
}
