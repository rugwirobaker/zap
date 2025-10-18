// Test 9: Server Missing Data Handler
// Verify that config without socket.data handler throws error

console.log("Test 9: Server Missing Data Handler");

try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: 13009,
    socket: {
      // No data handler - should fail
      open(connection) {}
    }
  });

  console.log("✗ FAILED: Server should not have been created without data handler");
  server.stop();

} catch (err) {
  console.log("  Error thrown as expected:", err);
  console.log("✓ PASSED: Missing data handler correctly rejected");
}
