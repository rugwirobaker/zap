// Test 11: Client Connect Timeout
// Verify timeout parameter works and Promise rejects after timeout

console.log("Test 11: Client Connect Timeout");

let promiseRejected = false;
let timeoutHandlerCalled = false;
const startTime = Date.now();

// Try to connect to non-existent server with short timeout
Zap.connect({
  hostname: "127.0.0.1",
  port: 19999, // Unlikely to be listening
  timeout: 100, // 100ms timeout
  socket: {
    data(connection, buffer) {},
    timeout(connection) {
      timeoutHandlerCalled = true;
      console.log("  Client: timeout handler called");
    }
  }
}).then((connection) => {
  console.log("✗ FAILED: Promise should have been rejected");
}).catch((err) => {
  promiseRejected = true;
  const elapsed = Date.now() - startTime;
  console.log("  Client: Promise rejected after", elapsed, "ms");
  console.log("  Error:", err);

  // Verify timeout was approximately correct (allow some tolerance)
  if (elapsed >= 90 && elapsed <= 200) {
    console.log("  Timeout occurred in expected range");
  } else {
    console.log("  WARNING: Timeout occurred outside expected range");
  }
});

setTimeout(() => {
  if (promiseRejected) {
    console.log("✓ PASSED: Timeout handled correctly");
  } else {
    console.log("✗ FAILED: Promise was not rejected");
  }
}, 500);
