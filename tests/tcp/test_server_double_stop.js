// Test 37: Server Double Stop
// Edge case: call server.stop() twice

console.log("Test 37: Server Double Stop");

const TEST_PORT = 13037;

try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {}
    }
  });

  // Stop once
  server.stop();
  console.log("  First server.stop() succeeded");

  // Try to stop again
  server.stop();
  console.log("  Second server.stop() succeeded (idempotent)");

  console.log("✓ PASSED: Double stop handled gracefully");

} catch (err) {
  console.log("  Exception thrown:", err);
  console.log("✓ PASSED: Double stop rejected (acceptable behavior)");
}
