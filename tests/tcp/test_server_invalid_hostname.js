// Test 8: Server Invalid Hostname
// Verify invalid hostname/IP strings are rejected

console.log("Test 8: Server Invalid Hostname");

const invalidHosts = [
  "999.999.999.999",
  "256.0.0.1",
  "not-a-valid-ip",
  "::gggg",
  ""
];

let failureCount = 0;

for (const host of invalidHosts) {
  try {
    const server = Zap.listen({
      hostname: host,
      port: 13008,
      socket: {
        data(connection, buffer) {}
      }
    });

    console.log("✗ Hostname", host, "should have failed but succeeded");
    server.stop();

  } catch (err) {
    console.log("  Hostname", host, "correctly rejected");
    failureCount++;
  }
}

if (failureCount === invalidHosts.length) {
  console.log("✓ PASSED: All invalid hostnames rejected");
} else {
  console.log("✗ FAILED:", failureCount, "of", invalidHosts.length, "hostnames rejected");
}
