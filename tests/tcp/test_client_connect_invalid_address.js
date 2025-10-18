// Test 14: Client Connect Invalid Address
// Verify invalid hostname/port cause errors

console.log("Test 14: Client Connect Invalid Address");

let testsPassed = 0;
let testsTotal = 0;

// Test invalid hostname
testsTotal++;
try {
  Zap.connect({
    hostname: "999.999.999.999",
    port: 13014,
    socket: {
      data(connection, buffer) {}
    }
  });
  console.log("✗ Invalid hostname should have thrown");
} catch (err) {
  console.log("  Invalid hostname correctly rejected:", err);
  testsPassed++;
}

// Test invalid port
testsTotal++;
try {
  Zap.connect({
    hostname: "127.0.0.1",
    port: -1,
    socket: {
      data(connection, buffer) {}
    }
  });
  console.log("✗ Invalid port should have thrown");
} catch (err) {
  console.log("  Invalid port correctly rejected:", err);
  testsPassed++;
}

if (testsPassed === testsTotal) {
  console.log("✓ PASSED: All invalid addresses rejected");
} else {
  console.log("✗ FAILED:", testsPassed, "of", testsTotal, "tests passed");
}
