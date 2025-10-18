// Test 7: Server Invalid Port
// Verify invalid port numbers are rejected

console.log("Test 7: Server Invalid Port");

const invalidPorts = [0, -1, 99999, 65536, 70000];
let failureCount = 0;

for (const port of invalidPorts) {
  try {
    const server = Zap.listen({
      hostname: "127.0.0.1",
      port: port,
      socket: {
        data(connection, buffer) {}
      }
    });

    console.log("✗ Port", port, "should have failed but succeeded");
    server.stop();

  } catch (err) {
    console.log("  Port", port, "correctly rejected:", err);
    failureCount++;
  }
}

if (failureCount === invalidPorts.length) {
  console.log("✓ PASSED: All invalid ports rejected");
} else {
  console.log("✗ FAILED:", failureCount, "of", invalidPorts.length, "ports rejected");
}
