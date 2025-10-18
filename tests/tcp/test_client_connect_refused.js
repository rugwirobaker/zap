// Test 12: Client Connect Refused
// Verify Promise rejects when connecting to closed port

console.log("Test 12: Client Connect Refused");

let promiseRejected = false;
let connectErrorHandlerCalled = false;

Zap.connect({
  hostname: "127.0.0.1",
  port: 19998, // Nothing listening here
  socket: {
    data(connection, buffer) {},
    connectError(connection, error) {
      connectErrorHandlerCalled = true;
      console.log("  Client: connectError handler called:", error);
    }
  }
}).then((connection) => {
  console.log("✗ FAILED: Promise should have been rejected");
}).catch((err) => {
  promiseRejected = true;
  console.log("  Client: Promise rejected:", err);
});

setTimeout(() => {
  if (promiseRejected) {
    console.log("✓ PASSED: Connection refused handled correctly");
  } else {
    console.log("✗ FAILED: Promise was not rejected");
  }
}, 500);
