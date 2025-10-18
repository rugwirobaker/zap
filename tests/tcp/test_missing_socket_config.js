// Test 40: Missing Socket Config
// Verify error when 'socket' property is missing

console.log("Test 40: Missing Socket Config");

try {
  const server = Zap.listen({
    hostname: "127.0.0.1",
    port: 13040
    // No 'socket' property
  });

  console.log("✗ FAILED: Should have thrown error for missing socket config");
  server.stop();

} catch (err) {
  console.log("  Error thrown as expected:", err);
  console.log("✓ PASSED: Missing socket config correctly rejected");
}
