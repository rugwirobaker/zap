// Test 13: Client Connect Without Timeout
// Verify client can connect without specifying timeout parameter

console.log("Test 13: Client Connect Without Timeout");

const TEST_PORT = 13013;
let connected = false;

const server = Zap.listen({
  hostname: "127.0.0.1",
  port: TEST_PORT,
  socket: {
    data(connection, buffer) {}
  }
});

setTimeout(() => {
  // Connect without timeout parameter
  Zap.connect({
    hostname: "127.0.0.1",
    port: TEST_PORT,
    socket: {
      data(connection, buffer) {},
      open(connection) {
        connected = true;
        console.log("  Client: Connected without timeout");
        connection.close();
      }
    }
  }).then((connection) => {
    console.log("  Client: Promise resolved");
  }).catch((err) => {
    console.log("✗ FAILED: Promise rejected:", err);
  });
}, 100);

setTimeout(() => {
  if (connected) {
    console.log("✓ PASSED: Connection without timeout succeeded");
  } else {
    console.log("✗ FAILED: Connection did not succeed");
  }
  server.stop();
}, 500);
